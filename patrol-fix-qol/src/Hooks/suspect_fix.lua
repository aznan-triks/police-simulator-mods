-- AI-05 / AI-07 / AI-07b / AI-08 / WNT-01: Suspect Fix (Hybrid ClientSafe + HostAuthoritative).
-- 1. Suppresses false "suspect lost / escaped" spam after transport/ambulance handover OR when
--    the suspect (including car thieves) is already handcuffed (AI-05, AI-07b).
-- 2. Freezes arrested NPCs on arrest transport arrival via StopMovementImmediately so they do not
--    wander away from the transport officer (AI-08).
-- 3. Detects & deduplicates identical PersonaId / name with duplicate bHasOpenWarrant in the same shift (WNT-01).
-- 4. Integrates cleanly with native Pause Menu Unstuck to reset nearby stuck NPC interaction states.
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local SuspectFix = {}

local mod_cfg = nil
local state = PatrolRules.create_suspect_fix_state()
local recent_npcs = {}
local recent_npc_order = {}
local active_detain_ability = nil
local last_interacted_npc = nil
local last_prune_at = 0

local MAX_RECENT_NPCS = 64
local MANUAL_RESET_RADIUS_CM = 600.0
local NPC_PRUNE_INTERVAL_SEC = 10.0

local NPC_CLASS_PATH = "/Game/Core/Game/Characters/Pedestrians/BP_HumanoidNpcActor.BP_HumanoidNpcActor_C"

local DETAIN_ACTIVATE_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/Detain/GA_Detain.GA_Detain_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/Detain/GA_Detain.GA_Detain_C:K2_ActivateAbility",
}

local DETAIN_END_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/Detain/GA_Detain.GA_Detain_C:K2_OnEndAbility",
  "Function /Game/Core/Game/Abilities/Actions/Detain/GA_Detain.GA_Detain_C:K2_OnEndAbility",
}

local HANDOVER_EXIT_CAR_HOOKS = {
  "/Game/Core/Game/Abilities/NPC/ArrestBackup/GA_ExitCarAndArrestNpc.GA_ExitCarAndArrestNpc_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/NPC/ArrestBackup/GA_ExitCarAndArrestNpc.GA_ExitCarAndArrestNpc_C:K2_ActivateAbility",
}

local HANDOVER_TO_PLAYER_HOOKS = {
  "/Game/Core/Game/Abilities/NPC/ArrestBackup/GA_HandOverArresteeToPlayer.GA_HandOverArresteeToPlayer_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/NPC/ArrestBackup/GA_HandOverArresteeToPlayer.GA_HandOverArresteeToPlayer_C:K2_ActivateAbility",
}

local HANDOVER_AMBULANCE_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/Ambulance/GA_CallAmbulance.GA_CallAmbulance_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/Ambulance/GA_CallAmbulance.GA_CallAmbulance_C:K2_ActivateAbility",
}

local HANDCUFF_CARNAP_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_Carnap.GA_Handcuff_Carnap_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_Carnap.GA_Handcuff_Carnap_C:K2_ActivateAbility",
}

local HANDCUFF_BASE_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/Handcuffing/GA_Handcuff.GA_Handcuff_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/Handcuffing/GA_Handcuff.GA_Handcuff_C:K2_ActivateAbility",
}

local WANTED_REP_HOOKS = {
  "/Script/Boston.WantedNpcStateComponent:OnRep_WantedNpc",
  "Function /Script/Boston.WantedNpcStateComponent:OnRep_WantedNpc",
}

local DEMAND_ID_WARRANT_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/GA_Demand_ID.GA_Demand_ID_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/GA_Demand_ID.GA_Demand_ID_C:K2_ActivateAbility",
}

local HISTORY_NPC_WARRANT_HOOKS = {
  "/Script/Boston.EncounterEntityHistoryComponent:AddNpcToHistory",
  "Function /Script/Boston.EncounterEntityHistoryComponent:AddNpcToHistory",
}

local SHIFT_STARTED_HOOKS = {
  "/Game/Core/Application/BP_GameState.BP_GameState_C:HandleShiftStarted",
  "Function /Game/Core/Application/BP_GameState.BP_GameState_C:HandleShiftStarted",
}

local ESCAPED_NOTIFY_HOOKS = {
  "/Script/Boston.WantedNpcStateComponent:NotifyWantedNpcEscaped",
  "Function /Script/Boston.WantedNpcStateComponent:NotifyWantedNpcEscaped",
  "/Game/Core/Game/Characters/Pedestrians/BP_HumanoidNpcActor.BP_HumanoidNpcActor_C:NotifyWantedNpcEscaped",
  "Function /Game/Core/Game/Characters/Pedestrians/BP_HumanoidNpcActor.BP_HumanoidNpcActor_C:NotifyWantedNpcEscaped",
}

local ENCOUNTER_NOTIF_HOOKS = {
  "/Game/Core/Game/GUI/Encounter/WBP_EncounterNotification.WBP_EncounterNotification_C:HandleReportAdded",
  "Function /Game/Core/Game/GUI/Encounter/WBP_EncounterNotification.WBP_EncounterNotification_C:HandleReportAdded",
}

local function read_xy(actor)
  if not UEBridge.IsValidObject(actor) then
    return nil, nil
  end
  local ok_l, loc = UEBridge.SafeInvoke(actor, "K2_GetActorLocation")
  if not ok_l or loc == nil then
    return nil, nil
  end
  local ok_xy, x, y = pcall(function()
    return loc.X or loc.x, loc.Y or loc.y
  end)
  if not ok_xy or type(x) ~= "number" or type(y) ~= "number" then
    return nil, nil
  end
  return x, y
end

local function prune_recent_npcs(now)
  local kept_order = {}
  local seen = {}
  for _, id in ipairs(recent_npc_order) do
    local entry = recent_npcs[id]
    if entry and UEBridge.IsValidObject(entry.obj) and not seen[id] then
      seen[id] = true
      kept_order[#kept_order + 1] = id
    else
      recent_npcs[id] = nil
    end
  end
  while #kept_order > MAX_RECENT_NPCS do
    local oldest = table.remove(kept_order, 1)
    recent_npcs[oldest] = nil
  end
  recent_npc_order = kept_order
  if last_interacted_npc ~= nil and not UEBridge.IsValidObject(last_interacted_npc) then
    last_interacted_npc = nil
  end
  if mod_cfg and mod_cfg.SuspectFix then
    PatrolRules.purge_suspect_fix_state(state, now, mod_cfg.SuspectFix)
  end
  last_prune_at = now
end

local function remember_npc(npc)
  if not UEBridge.IsValidObject(npc) then
    return nil
  end
  local id = UEBridge.GetFullNameSafe(npc)
  if id == "<invalid>" or id == "<unknown>" or id:find("Default__", 1, true) then
    return nil
  end
  local now = UEBridge.now_sec()
  if not recent_npcs[id] then
    recent_npc_order[#recent_npc_order + 1] = id
  end
  recent_npcs[id] = { obj = npc, at = now }
  if #recent_npc_order > MAX_RECENT_NPCS then
    prune_recent_npcs(now)
  end
  return id
end

-- Accepts last_interacted_npc ONLY if within MANUAL_RESET_RADIUS_CM (<= 600 cm) of player.
local function find_nearest_tracked_npc()
  local ch = UEBridge.GetLocalPlayerCharacter()
  local px, py = read_xy(ch)
  if px == nil or py == nil then
    return nil
  end

  local max_dist_sq = MANUAL_RESET_RADIUS_CM * MANUAL_RESET_RADIUS_CM
  if UEBridge.IsValidObject(last_interacted_npc) then
    local lx, ly = read_xy(last_interacted_npc)
    if lx ~= nil and ly ~= nil then
      local ldsq = (lx - px) * (lx - px) + (ly - py) * (ly - py)
      if ldsq <= max_dist_sq then
        return last_interacted_npc
      end
    end
  end

  local best_npc = nil
  local best_dist_sq = max_dist_sq
  for id, entry in pairs(recent_npcs) do
    local npc = entry and entry.obj
    if not UEBridge.IsValidObject(npc) then
      recent_npcs[id] = nil
    else
      local nx, ny = read_xy(npc)
      if nx ~= nil and ny ~= nil then
        local dsq = (nx - px) * (nx - px) + (ny - py) * (ny - py)
        if dsq <= best_dist_sq then
          best_dist_sq = dsq
          best_npc = npc
        end
      end
    end
  end
  return best_npc
end

local function resolve_npc_asc(npc)
  if not UEBridge.IsValidObject(npc) then
    return nil
  end
  local asc = UEBridge.SafeGetProperty(npc, "AbilitySystemComponent")
  if UEBridge.IsValidObject(asc) then
    return asc
  end
  asc = UEBridge.SafeGetProperty(npc, "AbilitySystem")
  if UEBridge.IsValidObject(asc) then
    return asc
  end
  return nil
end

local function apply_clear_effect_to_npc(npc, effect_prop_name)
  local asc = resolve_npc_asc(npc)
  if not UEBridge.IsValidObject(asc) then
    return false
  end
  local clear_cls = UEBridge.SafeGetProperty(npc, effect_prop_name)
  if not UEBridge.IsValidObject(clear_cls) then
    return false
  end
  local ok_ctx, effect_ctx = UEBridge.SafeInvoke(asc, "MakeEffectContext")
  if not ok_ctx or effect_ctx == nil then
    ModLog.Once("ai07_effect_ctx_warn", "WARN", "SuspectFix could not obtain MakeEffectContext() on NPC AbilitySystemComponent.")
    return false
  end
  local ok_apply = UEBridge.SafeInvoke(asc, "BP_ApplyGameplayEffectToSelf", clear_cls, 1.0, effect_ctx)
  return ok_apply == true
end

local function apply_suspect_reset(npc, decision)
  if decision.clear_local_interaction and UEBridge.IsValidObject(active_detain_ability) then
    local ended = UEBridge.SafeInvoke(active_detain_ability, "K2_EndAbility")
    if not ended then
      UEBridge.SafeInvoke(active_detain_ability, "K2_CancelAbility")
    end
    active_detain_ability = nil
  end

  local cleared_npc = false
  if decision.clear_server_state and UEBridge.IsValidObject(npc) then
    cleared_npc = apply_clear_effect_to_npc(npc, "ClearNpcStateEffectClass")
    if not cleared_npc then
      cleared_npc = apply_clear_effect_to_npc(npc, "ClearNpcTagsEffectClass")
    end
    if not cleared_npc then
      ModLog.Once("ai07_clear_fail", "WARN", "SuspectFix could not apply ClearNpcStateEffectClass/ClearNpcTagsEffectClass on NPC ASC.")
    end
  end

  PatrolRules.mark_suspect_reset(state, UEBridge.now_sec())
  ModLog.Info(string.format(
    "SuspectFix reset NPC interaction state (reason=%s, serverClear=%s, target=%s, total=%d).",
    tostring(decision.reason),
    tostring(cleared_npc),
    UEBridge.GetFullNameSafe(npc),
    state.reset_count
  ))
end

-- Resolve handover NPC in verified order: GetInteractibleNpc -> InteractibleActor -> GetNpcToTransport.
-- Never record the ability FullName in state.handed_over.
local function on_handover_event(self_ctx)
  if not mod_cfg or not mod_cfg.SuspectFix.Enabled then
    return
  end
  local ab = self_ctx:get()
  if not UEBridge.IsValidObject(ab) then
    return
  end
  local npc = nil
  local ok_int, int_npc = UEBridge.SafeInvoke(ab, "GetInteractibleNpc")
  if ok_int and UEBridge.IsValidObject(int_npc) then
    npc = int_npc
  end
  if not UEBridge.IsValidObject(npc) then
    local actor_prop = UEBridge.SafeGetProperty(ab, "InteractibleActor")
    if UEBridge.IsValidObject(actor_prop) then
      npc = actor_prop
    end
  end
  if not UEBridge.IsValidObject(npc) then
    local ok_tr, tr_npc = UEBridge.SafeInvoke(ab, "GetNpcToTransport")
    if ok_tr and UEBridge.IsValidObject(tr_npc) then
      npc = tr_npc
    end
  end

  local npc_id = remember_npc(npc)
  PatrolRules.mark_suspect_handed_over(state, npc_id, UEBridge.now_sec())
  ModLog.Debug("SuspectFix marked handover grace window (npc=" .. tostring(npc_id or "global_window") .. ").")

  -- AI-08: Hold arrested suspect in place when the arrest transport officer exits to pick them up.
  if UEBridge.IsValidObject(npc) and mod_cfg.SuspectFix.FreezeArrestedNpcOnTransportArrival then
    local is_host = UEBridge.CanRunModule("HostAuthoritative", mod_cfg) and UEBridge.HasServerAuthority()
    local freeze_dec = PatrolRules.evaluate_freeze_on_transport_arrival({
      is_host = is_host,
      has_target_npc = true,
    }, mod_cfg.SuspectFix)
    if freeze_dec.should_freeze then
      local move_comp = UEBridge.SafeGetProperty(npc, "NpcMovementComponent")
      if not UEBridge.IsValidObject(move_comp) then
        move_comp = UEBridge.SafeGetProperty(npc, "CharacterMovement")
      end
      if UEBridge.IsValidObject(move_comp) then
        if UEBridge.SafeInvoke(move_comp, "StopMovementImmediately") then
          state.frozen_on_transport_count = (state.frozen_on_transport_count or 0) + 1
          ModLog.Info("SuspectFix stopped arrested NPC movement on transport arrival (AI-08, target=" .. tostring(npc_id) .. ").")
        end
      end
    end
  end
end

local function read_npc_warrant_identity(npc)
  if not UEBridge.IsValidObject(npc) then
    return nil, false, nil
  end
  local pcomp = UEBridge.SafeGetProperty(npc, "PersonaDataComponent")
  if not UEBridge.IsValidObject(pcomp) then
    local ok_g, c = UEBridge.SafeInvoke(npc, "GetPersonaDataComponent")
    if ok_g and UEBridge.IsValidObject(c) then
      pcomp = c
    end
  end
  if not UEBridge.IsValidObject(pcomp) then
    return nil, false, nil
  end
  local ok_dyn, dyn = UEBridge.SafeInvoke(pcomp, "GetDynamicPersonaData")
  local has_warrant = false
  if ok_dyn and dyn ~= nil then
    local ok_w, bw = pcall(function()
      return dyn.bHasOpenWarrant
    end)
    if ok_w and bw == true then
      has_warrant = true
    end
  end
  if not has_warrant then
    return nil, false, pcomp
  end

  local ok_st, st_data = UEBridge.SafeInvoke(pcomp, "GetStaticPersonaData")
  local key = nil
  if ok_st and st_data ~= nil then
    local ok_id, pid = pcall(function()
      return st_data.PersonaId
    end)
    if ok_id and pid ~= nil then
      local s = UEBridge.ToNameString(pid)
      if s ~= "" and s ~= "0" and s ~= "None" then
        key = "pid:" .. s
      end
    end
    if not key then
      local ok_n, fn, ln = pcall(function()
        return UEBridge.ToNameString(st_data.FirstName), UEBridge.ToNameString(st_data.LastName)
      end)
      if ok_n and type(fn) == "string" and fn ~= "" and type(ln) == "string" and ln ~= "" then
        key = "name:" .. string.lower(fn .. "_" .. ln)
      end
    end
  end
  return key, true, pcomp
end

local function inspect_wanted_persona_duplicate(npc)
  if not mod_cfg or not mod_cfg.SuspectFix.Enabled or not mod_cfg.SuspectFix.DeduplicateOpenWarrantPersonas then
    return
  end
  if not UEBridge.IsValidObject(npc) then
    return
  end
  local persona_key, has_warrant, pcomp = read_npc_warrant_identity(npc)
  if not has_warrant or not persona_key then
    return
  end
  local npc_id = UEBridge.GetFullNameSafe(npc)
  local is_host = UEBridge.CanRunModule("HostAuthoritative", mod_cfg) and UEBridge.HasServerAuthority()
  local dec = PatrolRules.evaluate_duplicate_warrant_persona(state, {
    is_host = is_host,
    has_open_warrant = true,
    persona_key = persona_key,
    npc_id = npc_id,
  }, UEBridge.now_sec(), mod_cfg.SuspectFix)
  if dec.is_duplicate then
    local cleared = false
    if dec.should_clear_warrant and UEBridge.IsValidObject(pcomp) then
      local ok_dyn, dyn = UEBridge.SafeInvoke(pcomp, "GetDynamicPersonaData")
      if ok_dyn and dyn ~= nil then
        local ok_set = pcall(function()
          dyn.bHasOpenWarrant = false
        end)
        if ok_set then
          UEBridge.SafeInvoke(pcomp, "OnDynamicPersonaDataChanged")
          cleared = true
        end
      end
    end
    ModLog.Info(string.format(
      "SuspectFix detected duplicate open-warrant persona '%s' on %s (original=%s, clearedDuplicate=%s, WNT-01).",
      tostring(persona_key),
      tostring(npc_id),
      tostring(dec.original_npc_id),
      tostring(cleared)
    ))
  end
end

local function on_handcuff_track(self_ctx)
  if not mod_cfg or not mod_cfg.SuspectFix.Enabled then
    return
  end
  local ab = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(ab) then
    return
  end
  local ok_n, npc = UEBridge.SafeInvoke(ab, "GetInteractibleNpc")
  if not (ok_n and UEBridge.IsValidObject(npc)) then
    npc = UEBridge.SafeGetProperty(ab, "InteractibleActor")
  end
  local npc_id = remember_npc(npc)
  if npc_id then
    PatrolRules.mark_suspect_handcuffed(state, npc_id, UEBridge.now_sec())
  end
end

-- Pre-Hook on WantedNpcStateComponent / BP_HumanoidNpcActor_C:NotifyWantedNpcEscaped.
local function on_wanted_npc_escaped(self_ctx)
  if not mod_cfg or not mod_cfg.SuspectFix.Enabled then
    return
  end
  local obj = self_ctx:get()
  local npc = obj
  if UEBridge.IsValidObject(obj) then
    local ok_own, owner = UEBridge.SafeInvoke(obj, "GetOwner")
    if ok_own and UEBridge.IsValidObject(owner) then
      npc = owner
    end
  end
  local npc_id = UEBridge.IsValidObject(npc) and UEBridge.GetFullNameSafe(npc) or nil
  local is_cuffed = false
  if UEBridge.IsValidObject(npc) then
    local ok_c, cuffed_val = UEBridge.SafeInvoke(npc, "IsHandcuffed")
    if ok_c and cuffed_val == true then
      is_cuffed = true
    end
  end
  local suppress, reason = PatrolRules.should_suppress_lost_suspect(state, npc_id, UEBridge.now_sec(), mod_cfg.SuspectFix, {
    is_handcuffed = is_cuffed,
  })
  if not suppress then
    return
  end

  local removed_flee = false
  local allowed_host = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  if allowed_host and UEBridge.IsValidObject(npc) then
    local asc = resolve_npc_asc(npc)
    if UEBridge.IsValidObject(asc) then
      local flee_tags = {
        GameplayTags = {
          { TagName = UEBridge.MakeFName("NPC.State.CriminalFleeing") },
        },
      }
      local ok_rem = UEBridge.SafeInvoke(asc, "RemoveActiveEffectsWithGrantedTags", flee_tags)
      removed_flee = ok_rem == true
    end
    if not removed_flee then
      ModLog.Once("ai05_remove_flee_warn", "WARN", "SuspectFix could not invoke RemoveActiveEffectsWithGrantedTags on fleeing NPC ASC.")
    end
  end

  state.suppressed_lost_count = state.suppressed_lost_count + 1
  ModLog.Once(
    "ai05_suppress:" .. tostring(npc_id),
    "INFO",
    string.format(
      "SuspectFix suppressed false lost-suspect alert (reason=%s, removedFlee=%s, total=%d).",
      tostring(reason),
      tostring(removed_flee),
      state.suppressed_lost_count
    )
  )
end

-- Post-Hook on WBP_EncounterNotification_C:HandleReportAdded: close false post-handover report via CloseReportInstantly.
local function on_encounter_notification_post(self_ctx)
  if not mod_cfg or not mod_cfg.SuspectFix.Enabled then
    return
  end
  local suppress = PatrolRules.should_suppress_lost_suspect(state, nil, UEBridge.now_sec(), mod_cfg.SuspectFix)
  if not suppress then
    return
  end
  local widget = self_ctx:get()
  if UEBridge.IsValidObject(widget) then
    local closed = UEBridge.SafeInvoke(widget, "CloseReportInstantly")
    if closed then
      ModLog.Info("SuspectFix closed false post-handover encounter notification via CloseReportInstantly.")
    else
      ModLog.Once("ai05_close_report_warn", "WARN", "SuspectFix could not invoke WBP_EncounterNotification:CloseReportInstantly.")
    end
  end
end

local function run_watchdog_step()
  if not mod_cfg or not mod_cfg.SuspectFix.Enabled then
    return
  end
  local now = UEBridge.now_sec()
  if (now - last_prune_at) >= NPC_PRUNE_INTERVAL_SEC then
    prune_recent_npcs(now)
  end

  if not mod_cfg.SuspectFix.AutoResetStuckDetain or not state.active_detain then
    return
  end
  local allowed_client = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed_client then
    return
  end
  local is_host = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  local decision = PatrolRules.evaluate_suspect_reset(state, {
    is_host = is_host,
    has_target_npc = UEBridge.IsValidObject(last_interacted_npc),
  }, now, mod_cfg.SuspectFix)

  if decision.should_reset then
    apply_suspect_reset(last_interacted_npc, decision)
  end
end

function SuspectFix.trigger_manual_reset()
  if not mod_cfg or not mod_cfg.SuspectFix.Enabled then
    return
  end
  local allowed_client, role, deny_reason = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed_client then
    ModLog.Info("SuspectFix manual reset disabled (" .. tostring(deny_reason) .. ", role=" .. role .. ").")
    return
  end
  local is_host = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  local target_npc = find_nearest_tracked_npc()
  local decision = PatrolRules.evaluate_suspect_reset(state, {
    manual_trigger = true,
    is_host = is_host,
    has_target_npc = UEBridge.IsValidObject(target_npc) or UEBridge.IsValidObject(active_detain_ability),
  }, UEBridge.now_sec(), mod_cfg.SuspectFix)

  if decision.should_reset then
    apply_suspect_reset(target_npc, decision)
  else
    ModLog.Info("SuspectFix manual reset skipped: " .. tostring(decision.reason))
  end
end

function SuspectFix.init(cfg)
  mod_cfg = cfg
  state = PatrolRules.create_suspect_fix_state()
  recent_npcs = {}
  recent_npc_order = {}
  active_detain_ability = nil
  last_interacted_npc = nil
  last_prune_at = UEBridge.now_sec()

  local sec = cfg.SuspectFix
  if not sec.Enabled then
    ModLog.Debug("SuspectFix disabled in config.ini.")
    return
  end

  -- Avoid NotifyOnNewObject on BP_HumanoidNpcActor_C (fires for every streaming pedestrian in the city);
  -- NPCs are tracked directly on DetainActivate / Handover interaction hooks.
  UEBridge.SafeRegisterHook("AI07.DetainActivate", DETAIN_ACTIVATE_HOOKS, function(self_ctx)
    local ab = self_ctx:get()
    if UEBridge.IsValidObject(ab) then
      active_detain_ability = ab
      local ok_n, npc = UEBridge.SafeInvoke(ab, "GetInteractibleNpc")
      if not (ok_n and UEBridge.IsValidObject(npc)) then
        npc = UEBridge.SafeGetProperty(ab, "InteractibleActor")
      end
      local npc_id = remember_npc(npc)
      if UEBridge.IsValidObject(npc) then
        last_interacted_npc = npc
      end
      PatrolRules.track_detain_started(state, npc_id, UEBridge.now_sec())
    end
  end)

  UEBridge.SafeRegisterHook("AI07.DetainEnd", DETAIN_END_HOOKS, function()
    active_detain_ability = nil
    PatrolRules.track_detain_ended(state)
  end)

  -- Distinct hook_ids for each handover ability class so all three attach reliably.
  UEBridge.SafeRegisterHook("AI05.HandoverExitCar", HANDOVER_EXIT_CAR_HOOKS, on_handover_event)
  UEBridge.SafeRegisterHook("AI05.HandoverToPlayer", HANDOVER_TO_PLAYER_HOOKS, on_handover_event)
  UEBridge.SafeRegisterHook("AI05.HandoverAmbulance", HANDOVER_AMBULANCE_HOOKS, on_handover_event)

  -- AI-07b: Track handcuffed suspects (especially car thieves) so they never fire false escaped alerts.
  UEBridge.SafeRegisterHook("AI07b.HandcuffBase", HANDCUFF_BASE_HOOKS, on_handcuff_track)
  UEBridge.SafeRegisterHook("AI07b.HandcuffCarnap", HANDCUFF_CARNAP_HOOKS, on_handcuff_track)

  -- WNT-01: Deduplicate identical open-warrant personas within the same shift using verified hooks.
  UEBridge.SafeRegisterHook("WNT01.WantedRep", WANTED_REP_HOOKS, nil, function(self_ctx)
    local comp = self_ctx and self_ctx:get() or nil
    if UEBridge.IsValidObject(comp) then
      local ok_w, w_npc = UEBridge.SafeInvoke(comp, "GetWantedNpc")
      if ok_w and UEBridge.IsValidObject(w_npc) then
        inspect_wanted_persona_duplicate(w_npc)
      end
    end
  end)
  UEBridge.SafeRegisterHook("WNT01.DemandIdCheck", DEMAND_ID_WARRANT_HOOKS, nil, function(self_ctx)
    local ab = self_ctx and self_ctx:get() or nil
    if UEBridge.IsValidObject(ab) then
      local ok_n, npc = UEBridge.SafeInvoke(ab, "GetInteractibleNpc")
      if not (ok_n and UEBridge.IsValidObject(npc)) then
        npc = UEBridge.SafeGetProperty(ab, "InteractibleActor")
      end
      if UEBridge.IsValidObject(npc) then
        inspect_wanted_persona_duplicate(npc)
      end
    end
  end)
  UEBridge.SafeRegisterHook("WNT01.HistoryAddNpc", HISTORY_NPC_WARRANT_HOOKS, nil, function(_, param1)
    if param1 ~= nil then
      local ok_n, npc = pcall(function() return param1:get() end)
      if ok_n and UEBridge.IsValidObject(npc) then
        inspect_wanted_persona_duplicate(npc)
      end
    end
  end)
  UEBridge.SafeRegisterHook("WNT01.ShiftReset", SHIFT_STARTED_HOOKS, nil, function()
    state.seen_warrant_personas = {}
  end)

  UEBridge.SafeRegisterHook("AI05.WantedEscaped", ESCAPED_NOTIFY_HOOKS, on_wanted_npc_escaped)
  -- Post-Hook so HandleReportAdded finishes inserting the report before CloseReportInstantly removes it.
  UEBridge.SafeRegisterHook("AI05.EncounterNotif", ENCOUNTER_NOTIF_HOOKS, nil, on_encounter_notification_post)

  UEBridge.RegisterNativeUnstuckHandler("SuspectFix.ResetNpc", SuspectFix.trigger_manual_reset)

  if sec.AutoResetStuckDetain then
    local interval_ms = math.max(2000, math.floor(cfg.Performance.WatchdogIntervalMs))
    UEBridge.StartLoop("SuspectFix.Watchdog", interval_ms, run_watchdog_step)
  end
end

return SuspectFix
