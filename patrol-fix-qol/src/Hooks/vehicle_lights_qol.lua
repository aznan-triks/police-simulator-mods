-- VEH-01 / VEH-02: Patrol Vehicle Lights & Flashlight QoL (Hybrid ClientSafe / HostAuthoritative).
-- 1. Preserves active patrol car spotlights (AreSpotLightsOn -> SetSpotLightsOn / TurnSpotLightsOn)
--    and Matrix Sign state (Server_ChangeMatrixSignToStateInternal / MatrixSign.CurrentState)
--    when the officer exits the patrol vehicle (BP_PlayerPatrolCar_C:HandleDriverRemoved).
-- 2. Boosts patrol spotlights (SearchLightLeft / SearchLightRight) and the officer's shoulder
--    flashlight outside Focus Mode (BP_PlayerCharacter_C.Flashlight_Light_Shoulder).
-- Zero custom keybinds (100% native game hooks).
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local VehicleLightsQoL = {}

local mod_cfg = nil
local state = PatrolRules.create_vehicle_lights_state()
local base_light_values = setmetatable({}, { __mode = "k" })
local last_flashlight_eval_at = -1e9
local FLASHLIGHT_EVAL_MIN_INTERVAL_SEC = 0.25

local DRIVER_ADDED_HOOKS = {
  "/Game/Core/Game/Vehicles/Drivable/Base/BP_PlayerPatrolCar.BP_PlayerPatrolCar_C:HandleDriverAdded",
  "Function /Game/Core/Game/Vehicles/Drivable/Base/BP_PlayerPatrolCar.BP_PlayerPatrolCar_C:HandleDriverAdded",
}

local DRIVER_REMOVED_HOOKS = {
  "/Game/Core/Game/Vehicles/Drivable/Base/BP_PlayerPatrolCar.BP_PlayerPatrolCar_C:HandleDriverRemoved",
  "Function /Game/Core/Game/Vehicles/Drivable/Base/BP_PlayerPatrolCar.BP_PlayerPatrolCar_C:HandleDriverRemoved",
}

local SPOTLIGHTS_SET_HOOKS = {
  "/Script/Boston.VehicleLightComponent:Server_SetSpotLightsOn",
  "Function /Script/Boston.VehicleLightComponent:Server_SetSpotLightsOn",
}

local SPOTLIGHTS_ON_HOOKS = {
  "/Script/Boston.VehicleLightComponent:TurnSpotLightsOn",
  "Function /Script/Boston.VehicleLightComponent:TurnSpotLightsOn",
}

local SPOTLIGHTS_OFF_HOOKS = {
  "/Script/Boston.VehicleLightComponent:TurnSpotLightsOff",
  "Function /Script/Boston.VehicleLightComponent:TurnSpotLightsOff",
}

local MATRIX_CHANGE_HOOKS = {
  "/Script/Boston.PatrolVehicleMatrixSignComponent:Server_ChangeMatrixSignToStateInternal",
  "Function /Script/Boston.PatrolVehicleMatrixSignComponent:Server_ChangeMatrixSignToStateInternal",
}

local FLASHLIGHT_STATE_HOOKS = {
  "/Game/Core/Game/Characters/Player/BP_PlayerCharacter.BP_PlayerCharacter_C:HandleFlashlightStateChanged",
  "Function /Game/Core/Game/Characters/Player/BP_PlayerCharacter.BP_PlayerCharacter_C:HandleFlashlightStateChanged",
}

local FLASHLIGHT_CONTEXT_HOOKS = {
  "/Game/Core/Game/Characters/Player/BP_PlayerCharacter.BP_PlayerCharacter_C:LerpFlashlightContextVisibility",
  "Function /Game/Core/Game/Characters/Player/BP_PlayerCharacter.BP_PlayerCharacter_C:LerpFlashlightContextVisibility",
}

local function boost_spot_light_component(light_comp, intensity_mult, range_mult, max_intensity, max_radius)
  if not UEBridge.IsValidObject(light_comp) then
    return false
  end
  local base = base_light_values[light_comp]
  if not base then
    local orig_int, ok_i = UEBridge.SafeGetProperty(light_comp, "Intensity")
    local orig_rad, ok_r = UEBridge.SafeGetProperty(light_comp, "AttenuationRadius")
    if not (ok_i and type(orig_int) == "number" and orig_int > 0) then
      orig_int = nil
    end
    if not (ok_r and type(orig_rad) == "number" and orig_rad > 0) then
      orig_rad = nil
    end
    if orig_int == nil and orig_rad == nil then
      return false
    end
    base = { intensity = orig_int, radius = orig_rad }
    base_light_values[light_comp] = base
  end

  local changed = false
  if base.intensity ~= nil and type(intensity_mult) == "number" and intensity_mult > 1.0 then
    local target_i = PatrolRules.compute_light_boost(base.intensity, intensity_mult, max_intensity)
    if target_i ~= nil then
      local cur_i = UEBridge.SafeGetProperty(light_comp, "Intensity")
      if type(cur_i) ~= "number" or math.abs(cur_i - target_i) > 1.0 then
        local ok_set = UEBridge.SafeInvoke(light_comp, "SetIntensity", target_i)
        if not ok_set then
          ok_set = UEBridge.SafeSetProperty(light_comp, "Intensity", target_i)
        end
        if ok_set then
          changed = true
        end
      end
    end
  end

  if base.radius ~= nil and type(range_mult) == "number" and range_mult > 1.0 then
    local target_r = PatrolRules.compute_light_boost(base.radius, range_mult, max_radius)
    if target_r ~= nil then
      local cur_r = UEBridge.SafeGetProperty(light_comp, "AttenuationRadius")
      if type(cur_r) ~= "number" or math.abs(cur_r - target_r) > 5.0 then
        local ok_rad = UEBridge.SafeInvoke(light_comp, "SetAttenuationRadius", target_r)
        if not ok_rad then
          ok_rad = UEBridge.SafeSetProperty(light_comp, "AttenuationRadius", target_r)
        end
        if ok_rad then
          changed = true
        end
      end
    end
  end

  return changed
end

local function apply_patrol_spotlight_boost(veh)
  if not mod_cfg or not mod_cfg.VehicleLightsQoL.Enabled or not mod_cfg.VehicleLightsQoL.BoostPatrolSpotlights then
    return
  end
  if not UEBridge.IsValidObject(veh) then
    return
  end
  local sec = mod_cfg.VehicleLightsQoL
  local boosted_any = false
  for _, prop in ipairs({ "SearchLightLeft", "SearchLightRight" }) do
    local comp = UEBridge.SafeGetProperty(veh, prop)
    if UEBridge.IsValidObject(comp) then
      if boost_spot_light_component(comp, sec.SpotlightIntensityMultiplier, sec.SpotlightRangeMultiplier, 250000.0, 25000.0) then
        boosted_any = true
      end
    end
  end
  if boosted_any then
    state.boosted_lights_count = (state.boosted_lights_count or 0) + 1
    ModLog.Once("veh02_spotlights_boost", "INFO", string.format(
      "VehicleLightsQoL boosted patrol car spotlights (intensity=%.2fx, range=%.2fx).",
      sec.SpotlightIntensityMultiplier,
      sec.SpotlightRangeMultiplier
    ))
  end
end

local function apply_flashlight_boost(ch)
  if not mod_cfg or not mod_cfg.VehicleLightsQoL.Enabled or not mod_cfg.VehicleLightsQoL.BoostFlashlightOutsideFocus then
    return
  end
  if not UEBridge.IsValidObject(ch) then
    return
  end
  local sec = mod_cfg.VehicleLightsQoL
  local shoulder = UEBridge.SafeGetProperty(ch, "Flashlight_Light_Shoulder")
  if UEBridge.IsValidObject(shoulder) then
    if boost_spot_light_component(shoulder, sec.FlashlightIntensityMultiplier, sec.FlashlightRangeMultiplier, 120000.0, 12000.0) then
      state.boosted_lights_count = (state.boosted_lights_count or 0) + 1
      ModLog.Once("veh02_flashlight_boost", "INFO", string.format(
        "VehicleLightsQoL boosted shoulder flashlight outside Focus Mode (intensity=%.2fx, range=%.2fx).",
        sec.FlashlightIntensityMultiplier,
        sec.FlashlightRangeMultiplier
      ))
    end
  end
end

local function resolve_light_component(veh)
  if not UEBridge.IsValidObject(veh) then
    return nil
  end
  local ok_l, lc = UEBridge.SafeInvoke(veh, "GetVehicleLightComponent")
  if ok_l and UEBridge.IsValidObject(lc) then
    return lc
  end
  return nil
end

local function resolve_owner_vehicle(comp)
  if not UEBridge.IsValidObject(comp) then
    return nil
  end
  local ok_o, own = UEBridge.SafeInvoke(comp, "GetOwner")
  if ok_o and UEBridge.IsValidObject(own) then
    return own
  end
  return nil
end

local function read_vehicle_matrix_state(veh)
  if not UEBridge.IsValidObject(veh) then
    return nil, nil
  end
  local matrix_comp = UEBridge.SafeGetProperty(veh, "MatrixSign")
  if UEBridge.IsValidObject(matrix_comp) then
    local st, ok_st = UEBridge.SafeGetProperty(matrix_comp, "CurrentState")
    if ok_st and st ~= nil then
      return st, matrix_comp
    end
    return nil, matrix_comp
  end
  return nil, nil
end

local function snapshot_vehicle_lights(veh)
  if not UEBridge.IsValidObject(veh) then
    return nil
  end
  local veh_id = UEBridge.GetFullNameSafe(veh)
  local lc = resolve_light_component(veh)
  local spotlights_flag = nil
  if UEBridge.IsValidObject(lc) then
    local ok_sp, sp_on = UEBridge.SafeInvoke(lc, "AreSpotLightsOn")
    if ok_sp and type(sp_on) == "boolean" then
      spotlights_flag = sp_on
    end
  end
  local matrix_st = read_vehicle_matrix_state(veh)
  if spotlights_flag ~= nil or matrix_st ~= nil then
    PatrolRules.record_vehicle_lights_state(state, veh_id, spotlights_flag, matrix_st)
  end
  return veh_id
end

local function restore_preserved_lights(veh, veh_id, decision)
  if not UEBridge.IsValidObject(veh) or not decision then
    return
  end
  if decision.restore_spotlights then
    local lc = resolve_light_component(veh)
    if UEBridge.IsValidObject(lc) then
      local ok_cur, cur_on = UEBridge.SafeInvoke(lc, "AreSpotLightsOn")
      if not (ok_cur and cur_on == true) then
        local ok_set = UEBridge.SafeInvoke(lc, "Server_SetSpotLightsOn", true)
        if not ok_set then
          ok_set = UEBridge.SafeInvoke(lc, "SetSpotLightsOn", true)
        end
        if not ok_set then
          ok_set = UEBridge.SafeInvoke(lc, "TurnSpotLightsOn")
        end
        if ok_set then
          state.restored_spotlights_count = (state.restored_spotlights_count or 0) + 1
          ModLog.Info("VehicleLightsQoL kept patrol car spotlights ON after driver exit (" .. tostring(veh_id) .. ").")
        end
      end
    end
    apply_patrol_spotlight_boost(veh)
  end

  if decision.restore_matrix and decision.matrix_state ~= nil then
    local cur_m, matrix_comp = read_vehicle_matrix_state(veh)
    if UEBridge.IsValidObject(matrix_comp) and cur_m ~= decision.matrix_state then
      local ok_m = UEBridge.SafeInvoke(matrix_comp, "Server_ChangeMatrixSignToStateInternal", decision.matrix_state)
      if ok_m then
        state.restored_matrix_count = (state.restored_matrix_count or 0) + 1
        ModLog.Info("VehicleLightsQoL kept patrol car Matrix Sign active after driver exit (" .. tostring(veh_id) .. ").")
      end
    end
  end
end

local function on_driver_added(self_ctx)
  if not mod_cfg or not mod_cfg.VehicleLightsQoL.Enabled then
    return
  end
  local veh = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(veh) then
    return
  end
  snapshot_vehicle_lights(veh)
  apply_patrol_spotlight_boost(veh)
end

local function on_driver_removed_pre(self_ctx)
  if not mod_cfg or not mod_cfg.VehicleLightsQoL.Enabled then
    return
  end
  local veh = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(veh) then
    return
  end
  -- Snapshot active spotlight / matrix state right BEFORE the engine clears them on driver exit.
  snapshot_vehicle_lights(veh)
end

local function on_driver_removed_post(self_ctx)
  if not mod_cfg or not mod_cfg.VehicleLightsQoL.Enabled then
    return
  end
  if not UEBridge.CanRunModule("ClientSafe", mod_cfg) then
    return
  end
  local veh = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(veh) then
    return
  end
  local veh_id = UEBridge.GetFullNameSafe(veh)
  local decision = PatrolRules.evaluate_lights_on_driver_exit(state, veh_id, mod_cfg.VehicleLightsQoL)
  if not decision.restore_spotlights and not decision.restore_matrix then
    return
  end
  UEBridge.SafeExecuteWithDelay(200, function()
    restore_preserved_lights(veh, veh_id, decision)
  end)
  UEBridge.SafeExecuteWithDelay(650, function()
    restore_preserved_lights(veh, veh_id, decision)
  end)
end

local function on_spotlights_set(self_ctx, b_on_param)
  if not mod_cfg or not mod_cfg.VehicleLightsQoL.Enabled then
    return
  end
  local comp = self_ctx and self_ctx:get() or nil
  local veh = resolve_owner_vehicle(comp)
  if not UEBridge.IsValidObject(veh) then
    return
  end
  local flag = nil
  if b_on_param ~= nil then
    local ok_p, v = pcall(function()
      return b_on_param:get()
    end)
    if ok_p and type(v) == "boolean" then
      flag = v
    end
  end
  if flag ~= nil then
    if flag == false then
      -- Only record manual OFF while a driver is seated; ignore driverless auto-shutdown.
      local ok_drv, drv = UEBridge.SafeInvoke(veh, "GetDriver")
      if not (ok_drv and UEBridge.IsValidObject(drv)) then
        return
      end
    end
    PatrolRules.record_vehicle_lights_state(state, UEBridge.GetFullNameSafe(veh), flag, nil)
    if flag == true then
      apply_patrol_spotlight_boost(veh)
    end
  end
end

local function on_matrix_changed(self_ctx, state_param)
  if not mod_cfg or not mod_cfg.VehicleLightsQoL.Enabled then
    return
  end
  local comp = self_ctx and self_ctx:get() or nil
  local veh = resolve_owner_vehicle(comp)
  if not UEBridge.IsValidObject(veh) then
    return
  end
  local new_st = nil
  if state_param ~= nil then
    local ok_p, v = pcall(function()
      return state_param:get()
    end)
    if ok_p and v ~= nil then
      new_st = v
    end
  end
  if new_st ~= nil then
    local is_blank = (new_st == 0)
    if is_blank then
      local ok_drv, drv = UEBridge.SafeInvoke(veh, "GetDriver")
      if not (ok_drv and UEBridge.IsValidObject(drv)) then
        return
      end
    end
    PatrolRules.record_vehicle_lights_state(state, UEBridge.GetFullNameSafe(veh), nil, new_st)
  end
end

local function on_flashlight_event(self_ctx)
  if not mod_cfg or not mod_cfg.VehicleLightsQoL.Enabled or not mod_cfg.VehicleLightsQoL.BoostFlashlightOutsideFocus then
    return
  end
  local now = UEBridge.now_sec()
  if (now - last_flashlight_eval_at) < FLASHLIGHT_EVAL_MIN_INTERVAL_SEC then
    return
  end
  last_flashlight_eval_at = now
  local ch = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(ch) then
    ch = UEBridge.GetLocalPlayerCharacter()
  end
  if UEBridge.IsValidObject(ch) then
    apply_flashlight_boost(ch)
  end
end

function VehicleLightsQoL.init(cfg)
  mod_cfg = cfg
  state = PatrolRules.create_vehicle_lights_state()
  base_light_values = setmetatable({}, { __mode = "k" })
  last_flashlight_eval_at = -1e9

  if not cfg.VehicleLightsQoL.Enabled then
    ModLog.Debug("VehicleLightsQoL disabled in config.ini.")
    return
  end

  UEBridge.SafeRegisterHook("VEH01.DriverAdded", DRIVER_ADDED_HOOKS, nil, on_driver_added)
  UEBridge.SafeRegisterHook("VEH01.DriverRemoved", DRIVER_REMOVED_HOOKS, on_driver_removed_pre, on_driver_removed_post)
  UEBridge.SafeRegisterHook("VEH01.SpotLightsSet", SPOTLIGHTS_SET_HOOKS, on_spotlights_set)
  UEBridge.SafeRegisterHook("VEH01.SpotLightsOn", SPOTLIGHTS_ON_HOOKS, function(self_ctx)
    local comp = self_ctx and self_ctx:get() or nil
    local veh = resolve_owner_vehicle(comp)
    if UEBridge.IsValidObject(veh) then
      PatrolRules.record_vehicle_lights_state(state, UEBridge.GetFullNameSafe(veh), true, nil)
      apply_patrol_spotlight_boost(veh)
    end
  end)
  UEBridge.SafeRegisterHook("VEH01.SpotLightsOff", SPOTLIGHTS_OFF_HOOKS, function(self_ctx)
    local comp = self_ctx and self_ctx:get() or nil
    local veh = resolve_owner_vehicle(comp)
    if UEBridge.IsValidObject(veh) then
      local ok_drv, drv = UEBridge.SafeInvoke(veh, "GetDriver")
      -- Only treat manual OFF while seated as intentional turn-off; ignore driverless auto-shutdown.
      if ok_drv and UEBridge.IsValidObject(drv) then
        PatrolRules.record_vehicle_lights_state(state, UEBridge.GetFullNameSafe(veh), false, nil)
      end
    end
  end)
  UEBridge.SafeRegisterHook("VEH01.MatrixSignChange", MATRIX_CHANGE_HOOKS, on_matrix_changed)
  UEBridge.SafeRegisterHook("VEH02.FlashlightState", FLASHLIGHT_STATE_HOOKS, nil, on_flashlight_event)
  UEBridge.SafeRegisterHook("VEH02.FlashlightContext", FLASHLIGHT_CONTEXT_HOOKS, nil, on_flashlight_event)
end

return VehicleLightsQoL
