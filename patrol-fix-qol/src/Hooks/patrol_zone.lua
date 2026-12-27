-- AI-01 / AI-01b / TRF-04: Patrol Zone Grace, Server Jurisdiction Buffer & Pull-Over Stay-In-Zone Guard.
-- 1. Expands BufferRadiusCm and softens out-of-zone cues on GC_PlayerInBufferRadius_C
--    during active pursuits or active callouts.
-- 2. Extends server-side PlayerJurisdictionBalancingData (CityBufferZoneRadiusInMeters /
--    HighwayBufferZoneRadiusInMeters) and PlayerJurisdictionGameService / PlayerJurisdictionComponent
--    (BufferZoneRange / DecisionBufferZoneRange) so pursuits near borders don't fail shifts abruptly.
-- 3. Enforces bFilterPointsInJurisdiction + bCheckJurisdictionArea and clamps PullOverInstigatorComponent
--    AdditionalSpotsToLookAheadInTrafficStop so pulled-over & fleeing vehicles stay inside the assigned patrol zone.
-- Note: exact verified property spelling in GC_PlayerInBufferRadius.uasset is "IsLeavingAsssignedArea" (triple 's').
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local PatrolZone = {}

local mod_cfg = nil
local zone_state = PatrolRules.create_patrol_zone_state()
local patched_cues = setmetatable({}, { __mode = "k" })
local patched_jurisdiction = setmetatable({}, { __mode = "k" })
local patched_pullover = setmetatable({}, { __mode = "k" })
local suppressed_cues = setmetatable({}, { __mode = "k" })
local last_cue_eval_at = -1e9
local CUE_EVAL_MIN_INTERVAL_SEC = 0.25

local BUFFER_CUE_HOOKS = {
  "/Game/Core/Game/Abilities/Cues/AssignedArea/GC_PlayerInBufferRadius.GC_PlayerInBufferRadius_C:K2_HandleGameplayCue",
  "Function /Game/Core/Game/Abilities/Cues/AssignedArea/GC_PlayerInBufferRadius.GC_PlayerInBufferRadius_C:K2_HandleGameplayCue",
}

local BUFFER_POSTPROCESS_HOOKS = {
  "/Game/Core/Game/Abilities/Cues/AssignedArea/GC_PlayerInBufferRadius.GC_PlayerInBufferRadius_C:UpdatePostProcess",
  "Function /Game/Core/Game/Abilities/Cues/AssignedArea/GC_PlayerInBufferRadius.GC_PlayerInBufferRadius_C:UpdatePostProcess",
}

local SHIFT_STARTED_HOOKS = {
  "/Game/Core/Application/BP_GameState.BP_GameState_C:HandleShiftStarted",
  "Function /Game/Core/Application/BP_GameState.BP_GameState_C:HandleShiftStarted",
}

local CLIENT_RESTART_HOOKS = {
  "/Script/Engine.PlayerController:ClientRestart",
  "Function /Script/Engine.PlayerController:ClientRestart",
}

local TRY_PULL_OVER_HOOKS = {
  "/Script/Boston.PullOverInstigatorComponent:Server_TryPullOverVehicle",
  "Function /Script/Boston.PullOverInstigatorComponent:Server_TryPullOverVehicle",
}

local function read_horizontal_speed_sq(actor)
  if not UEBridge.IsValidObject(actor) then
    return nil
  end
  local ok_vel, vel = UEBridge.SafeInvoke(actor, "GetVelocity")
  if not ok_vel or vel == nil then
    return nil
  end
  local ok_xy, speed_sq = pcall(function()
    local vx = vel.X or 0
    local vy = vel.Y or 0
    return vx * vx + vy * vy
  end)
  if ok_xy and type(speed_sq) == "number" then
    return speed_sq
  end
  return nil
end

local function is_vehicle_siren_active(veh)
  if not UEBridge.IsValidObject(veh) then
    return false
  end
  local siren_on, ok_direct = UEBridge.SafeGetProperty(veh, "bSirenIsOn")
  if ok_direct and siren_on == true then
    return true
  end
  local siren_comp = UEBridge.SafeGetProperty(veh, "SirenComponent")
  if UEBridge.IsValidObject(siren_comp) then
    local comp_on = UEBridge.SafeGetProperty(siren_comp, "bSirenIsOn")
    if comp_on == true then
      return true
    end
    local ok_fn, fn_on = UEBridge.SafeInvoke(siren_comp, "IsSirenOn")
    if ok_fn and fn_on == true then
      return true
    end
  end
  return false
end

local function has_active_callout_on_component(callout_state)
  if not UEBridge.IsValidObject(callout_state) then
    return false
  end
  local ok_list, active_list = UEBridge.SafeInvoke(callout_state, "GetCurrentlyActiveCallouts")
  if ok_list and active_list ~= nil then
    local ok_num, arr_num = pcall(function()
      if active_list.GetArrayNum ~= nil then
        return active_list:GetArrayNum()
      end
      if type(active_list) == "table" then
        return #active_list
      end
      return nil
    end)
    if ok_num and type(arr_num) == "number" and arr_num > 0 then
      return true
    end
  end
  local scenario, ok_sc = UEBridge.SafeGetProperty(callout_state, "CurrentlyActiveCalloutScenario")
  if ok_sc and scenario ~= nil then
    if UEBridge.IsValidObject(scenario) then
      return true
    end
    local sc_str = UEBridge.ToNameString(scenario)
    if sc_str ~= "" and string.lower(sc_str) ~= "none" then
      return true
    end
  end
  return false
end

local function detect_active_pursuit_or_encounter()
  local gs = UEBridge.GetGameState()
  local has_callout = false
  if UEBridge.IsValidObject(gs) then
    local callout_state = UEBridge.SafeGetProperty(gs, "CalloutSystemStateComponent")
    if UEBridge.IsValidObject(callout_state) then
      has_callout = has_active_callout_on_component(callout_state)
    end
  end

  local ch = UEBridge.GetLocalPlayerCharacter()
  local has_pursuit = false
  if UEBridge.IsValidObject(ch) then
    local ok_veh, veh = UEBridge.SafeInvoke(ch, "GetDrivingVehicle")
    if ok_veh and UEBridge.IsValidObject(veh) then
      if is_vehicle_siren_active(veh) then
        has_pursuit = true
      end
    else
      local ok_spr, is_sprinting = UEBridge.SafeInvoke(ch, "IsSprinting")
      if ok_spr and is_sprinting == true then
        has_pursuit = true
      else
        local speed_sq = read_horizontal_speed_sq(ch)
        if speed_sq ~= nil and speed_sq > 202500 then
          has_pursuit = true
        end
      end
    end
  end

  return has_pursuit, has_callout
end

local function apply_server_jurisdiction_and_pullover_guards(pullover_comp_hint)
  if not mod_cfg or not mod_cfg.PatrolZone.Enabled then
    return
  end
  if not UEBridge.CanRunModule("HostAuthoritative", mod_cfg) or not UEBridge.HasServerAuthority() then
    return
  end
  local sec = mod_cfg.PatrolZone

  -- 1. Extend real server-side jurisdiction buffer data asset (vanilla: 50m city, 150m highway).
  if sec.ExtendServerJurisdictionBuffer == true then
    local bal = UEBridge.FindFirstCached("PlayerJurisdictionBalancingData")
    if UEBridge.IsValidObject(bal) and not patched_jurisdiction[bal] then
      local base_city, ok_c = UEBridge.SafeGetProperty(bal, "CityBufferZoneRadiusInMeters")
      local base_hw, ok_h = UEBridge.SafeGetProperty(bal, "HighwayBufferZoneRadiusInMeters")
      local res = PatrolRules.compute_jurisdiction_radii(
        ok_c and base_city or nil,
        ok_h and base_hw or nil,
        sec
      )
      if res.should_patch then
        local changed = false
        if res.city_m ~= nil and UEBridge.SafeSetProperty(bal, "CityBufferZoneRadiusInMeters", res.city_m) then
          changed = true
        end
        if res.highway_m ~= nil and UEBridge.SafeSetProperty(bal, "HighwayBufferZoneRadiusInMeters", res.highway_m) then
          changed = true
        end
        if changed then
          patched_jurisdiction[bal] = true
          ModLog.Once("pz_srv_bal", "INFO", string.format(
            "PatrolZone extended DA_PlayerJurisdictionBalancingData (city=%.0fm->%.0fm, highway=%.0fm->%.0fm).",
            tonumber(base_city) or 0,
            tonumber(res.city_m) or 0,
            tonumber(base_hw) or 0,
            tonumber(res.highway_m) or 0
          ))
        end
      end
    end

    for _, cls in ipairs({ "PlayerJurisdictionGameService", "PlayerJurisdictionComponent" }) do
      local svc = UEBridge.FindFirstCached(cls)
      if UEBridge.IsValidObject(svc) and not patched_jurisdiction[svc] then
        local changed_svc = false
        local extra_cm = (sec.ExtraBufferRadiusMeters or 0.0) * 100.0
        for _, prop in ipairs({ "BufferZoneRange", "DecisionBufferZoneRange" }) do
          local cur_val, ok_v = UEBridge.SafeGetProperty(svc, prop)
          if ok_v and type(cur_val) == "number" and cur_val > 0 and extra_cm > 0 then
            local delta = (cur_val < 500) and sec.ExtraBufferRadiusMeters or extra_cm
            if UEBridge.SafeSetProperty(svc, prop, cur_val + delta) then
              changed_svc = true
            end
          end
        end
        if sec.KeepTrafficStopsInPatrolZone == true then
          if UEBridge.SafeSetProperty(svc, "bFilterPointsInJurisdiction", true) then
            changed_svc = true
          end
        end
        if sec.EnforceJurisdictionForFleeingVehicles == true then
          if UEBridge.SafeSetProperty(svc, "bCheckJurisdictionArea", true) then
            changed_svc = true
          end
        end
        if changed_svc then
          patched_jurisdiction[svc] = true
          ModLog.Once("pz_srv_" .. cls, "INFO", "PatrolZone enforced server jurisdiction filter & extended range on " .. cls .. ".")
        end
      end
    end
  end

  -- 2. Keep pulled-over traffic stop vehicles inside the assigned patrol zone (TRF-04 / AI-01b).
  if sec.KeepTrafficStopsInPatrolZone == true then
    local po = UEBridge.IsValidObject(pullover_comp_hint) and pullover_comp_hint or UEBridge.FindFirstCached("PullOverInstigatorComponent")
    if UEBridge.IsValidObject(po) and not patched_pullover[po] then
      local cur_spots, ok_s = UEBridge.SafeGetProperty(po, "AdditionalSpotsToLookAheadInTrafficStop")
      local clamp = PatrolRules.compute_pullover_lookahead(ok_s and cur_spots or nil, sec)
      if clamp.should_clamp then
        if UEBridge.SafeSetProperty(po, "AdditionalSpotsToLookAheadInTrafficStop", clamp.target_spots) then
          patched_pullover[po] = true
          ModLog.Once("pz_pullover_clamp", "INFO", string.format(
            "PatrolZone tightened PullOverInstigatorComponent.AdditionalSpotsToLookAheadInTrafficStop (%s -> %d) to prevent out-of-zone pull-overs.",
            tostring(cur_spots),
            clamp.target_spots
          ))
        end
      else
        patched_pullover[po] = true
      end
    end
  end
end

local function apply_buffer_extension(cue_obj)
  if not UEBridge.IsValidObject(cue_obj) or patched_cues[cue_obj] then
    return
  end
  local extra_m = mod_cfg.PatrolZone.ExtraBufferRadiusMeters
  if extra_m <= 0 then
    return
  end
  local base_cm, ok = UEBridge.SafeGetProperty(cue_obj, "BufferRadiusCm")
  if ok and type(base_cm) == "number" then
    local new_cm = PatrolRules.effective_buffer_radius_cm(base_cm, extra_m)
    if UEBridge.SafeSetProperty(cue_obj, "BufferRadiusCm", new_cm) then
      patched_cues[cue_obj] = true
      ModLog.Once(
        "pz_buffer_ext",
        "INFO",
        string.format("PatrolZone extended GC_PlayerInBufferRadius BufferRadiusCm: %.0f -> %.0f (+%.0fm).", base_cm, new_cm, extra_m)
      )
    end
  end
end

local function handle_buffer_cue(self_ctx)
  if not mod_cfg or not mod_cfg.PatrolZone.Enabled then
    return
  end
  local cue_obj = self_ctx:get()
  if not UEBridge.IsValidObject(cue_obj) then
    return
  end

  -- UpdatePostProcess can tick every frame near district borders: throttle full evaluation to 4 Hz.
  local now = UEBridge.now_sec()
  if (now - last_cue_eval_at) < CUE_EVAL_MIN_INTERVAL_SEC then
    if suppressed_cues[cue_obj] then
      UEBridge.SafeSetProperty(cue_obj, "TargetPostWeight", 0.0)
    end
    return
  end
  last_cue_eval_at = now

  local allowed = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  if allowed then
    apply_buffer_extension(cue_obj)
    apply_server_jurisdiction_and_pullover_guards(nil)
  end

  -- Exact asset property name includes triple 's': IsLeavingAsssignedArea.
  local is_leaving = UEBridge.SafeGetProperty(cue_obj, "IsLeavingAsssignedArea")
  if type(is_leaving) ~= "boolean" then
    return
  end

  local has_pursuit, has_encounter = detect_active_pursuit_or_encounter()
  local decision = PatrolRules.evaluate_buffer_grace(zone_state, {
    is_leaving_area = is_leaving == true,
    has_active_pursuit = has_pursuit,
    has_active_encounter = has_encounter,
  }, now, mod_cfg.PatrolZone)

  if decision.suppress_warning then
    UEBridge.SafeSetProperty(cue_obj, "bWantsToShowInUI", false)
    UEBridge.SafeSetProperty(cue_obj, "TargetPostWeight", 0.0)
    suppressed_cues[cue_obj] = true
    ModLog.Changed(
      "pz_grace",
      decision.reason,
      "INFO",
      string.format(
        "PatrolZone grace active (reason=%s, remaining=%.1fs); suppressing out-of-zone warning.",
        tostring(decision.reason),
        decision.grace_remaining_sec
      )
    )
  else
    if suppressed_cues[cue_obj] then
      if is_leaving == true then
        UEBridge.SafeSetProperty(cue_obj, "bWantsToShowInUI", true)
      end
      suppressed_cues[cue_obj] = nil
    end
    ModLog.Changed("pz_grace", "inactive", "DEBUG", "PatrolZone grace inactive (" .. tostring(decision.reason) .. ").")
  end
end

function PatrolZone.init(cfg)
  mod_cfg = cfg
  zone_state = PatrolRules.create_patrol_zone_state()
  patched_cues = setmetatable({}, { __mode = "k" })
  patched_jurisdiction = setmetatable({}, { __mode = "k" })
  patched_pullover = setmetatable({}, { __mode = "k" })
  suppressed_cues = setmetatable({}, { __mode = "k" })
  last_cue_eval_at = -1e9

  if not cfg.PatrolZone.Enabled then
    ModLog.Debug("PatrolZone disabled in config.ini.")
    return
  end

  UEBridge.SafeRegisterHook("AI01.BufferCueHandle", BUFFER_CUE_HOOKS, handle_buffer_cue)
  UEBridge.SafeRegisterHook("AI01.BufferPostProcess", BUFFER_POSTPROCESS_HOOKS, handle_buffer_cue)
  UEBridge.SafeRegisterHook("AI01b.ShiftStartedJurisdiction", SHIFT_STARTED_HOOKS, nil, function()
    UEBridge.SafeExecuteWithDelay(1200, function()
      apply_server_jurisdiction_and_pullover_guards(nil)
    end)
  end)
  UEBridge.SafeRegisterHook("AI01b.ClientRestartJurisdiction", CLIENT_RESTART_HOOKS, nil, function()
    UEBridge.SafeExecuteWithDelay(1500, function()
      apply_server_jurisdiction_and_pullover_guards(nil)
    end)
  end)
  UEBridge.SafeRegisterHook("AI01b.TryPullOverStayInZone", TRY_PULL_OVER_HOOKS, function(self_ctx)
    local po = self_ctx and self_ctx:get() or nil
    apply_server_jurisdiction_and_pullover_guards(po)
  end)
end

return PatrolZone
