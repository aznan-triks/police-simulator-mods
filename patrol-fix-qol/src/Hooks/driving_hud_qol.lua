-- QOL-12: Driving HUD & First-Person Camera QoL (ClientSafe, 100% Native Integration).
-- Verified against WBP_Minimap_ThirdPerson.uasset, WBP_Minimap_Base.uasset, WBP_Speedometer.uasset,
-- GA_Tool_FocusMode_Aiming.uasset, BP_FirstPersonCarCameraControlComponent.uasset, and
-- BP_ThirdPersonCarCameraControlComponent.uasset:
--   1. Keeps the HUD minimap (WBP_Minimap_ThirdPerson_C / WBP_Minimap_Base) visible & active in
--      FirstPerson driver, FirstPersonCodriver, and DashCam views instead of collapsing it.
--   2. Keeps WBP_Speedometer_C visible in FirstPerson vehicle view for readable speed/gear info.
--   3. Automatically hides the minimap while using Focus Mode on foot (GA_Tool_FocusMode_Aiming_C)
--      so crime scene clues & investigation details are never obscured — zero custom hotkeys.
--   4. Optional DisableVehicleCameraAutoRecenter toggle on vehicle camera control components.
-- Zero FindAllOf scans, zero ReceiveTick hooks, zero background polling loops (100% event-driven).
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local DrivingHudQoL = {}

local mod_cfg = nil
local state = PatrolRules.create_driving_hud_state()
local cached_minimap = nil
local cached_speedometer = nil
local in_minimap_apply = false
local in_speedo_apply = false

-- UE4 ESlateVisibility enum values
local VISIBILITY_COLLAPSED = 1
local VISIBILITY_HIT_TEST_INVISIBLE = 3

local MINIMAP_TP_CLASS_PATH = "/Game/Core/Game/GUI/WorldMap/MiniMap/WBP_Minimap_ThirdPerson.WBP_Minimap_ThirdPerson_C"
local SPEEDOMETER_CLASS_PATH = "/Game/Core/Game/GUI/Speedometer/WBP_Speedometer.WBP_Speedometer_C"

local MINIMAP_INIT_HOOKS = {
  "/Game/Core/Game/GUI/WorldMap/MiniMap/WBP_Minimap_ThirdPerson.WBP_Minimap_ThirdPerson_C:OnInitialized",
  "Function /Game/Core/Game/GUI/WorldMap/MiniMap/WBP_Minimap_ThirdPerson.WBP_Minimap_ThirdPerson_C:OnInitialized",
}

local MINIMAP_UPDATE_VIS_HOOKS = {
  "/Game/Core/Game/GUI/WorldMap/MiniMap/WBP_Minimap_ThirdPerson.WBP_Minimap_ThirdPerson_C:UpdateVisibilityForViewMode",
  "Function /Game/Core/Game/GUI/WorldMap/MiniMap/WBP_Minimap_ThirdPerson.WBP_Minimap_ThirdPerson_C:UpdateVisibilityForViewMode",
}

local MINIMAP_VIEWMODE_HOOKS = {
  "/Game/Core/Game/GUI/WorldMap/MiniMap/WBP_Minimap_ThirdPerson.WBP_Minimap_ThirdPerson_C:HandleCarViewModeChanged",
  "Function /Game/Core/Game/GUI/WorldMap/MiniMap/WBP_Minimap_ThirdPerson.WBP_Minimap_ThirdPerson_C:HandleCarViewModeChanged",
}

local MINIMAP_ENTER_HOOKS = {
  "/Game/Core/Game/GUI/WorldMap/MiniMap/WBP_Minimap_ThirdPerson.WBP_Minimap_ThirdPerson_C:HandleVehicleEntered",
  "Function /Game/Core/Game/GUI/WorldMap/MiniMap/WBP_Minimap_ThirdPerson.WBP_Minimap_ThirdPerson_C:HandleVehicleEntered",
}

local MINIMAP_EXIT_HOOKS = {
  "/Game/Core/Game/GUI/WorldMap/MiniMap/WBP_Minimap_ThirdPerson.WBP_Minimap_ThirdPerson_C:HandleVehicleExited",
  "Function /Game/Core/Game/GUI/WorldMap/MiniMap/WBP_Minimap_ThirdPerson.WBP_Minimap_ThirdPerson_C:HandleVehicleExited",
}

local SPEEDO_INIT_HOOKS = {
  "/Game/Core/Game/GUI/Speedometer/WBP_Speedometer.WBP_Speedometer_C:OnInitialized",
  "Function /Game/Core/Game/GUI/Speedometer/WBP_Speedometer.WBP_Speedometer_C:OnInitialized",
}

local SPEEDO_UPDATE_VIS_HOOKS = {
  "/Game/Core/Game/GUI/Speedometer/WBP_Speedometer.WBP_Speedometer_C:UpdateSpeedometerVisibilityFromViewmode",
  "Function /Game/Core/Game/GUI/Speedometer/WBP_Speedometer.WBP_Speedometer_C:UpdateSpeedometerVisibilityFromViewmode",
}

local SPEEDO_VIEWMODE_HOOKS = {
  "/Game/Core/Game/GUI/Speedometer/WBP_Speedometer.WBP_Speedometer_C:HandleOnCarViewModeChanged",
  "Function /Game/Core/Game/GUI/Speedometer/WBP_Speedometer.WBP_Speedometer_C:HandleOnCarViewModeChanged",
}

local FP_CAM_ACTIVATE_HOOKS = {
  "/Game/Core/Game/Vehicles/Drivable/BP_FirstPersonCarCameraControlComponent.BP_FirstPersonCarCameraControlComponent_C:BlueprintActivate",
  "Function /Game/Core/Game/Vehicles/Drivable/BP_FirstPersonCarCameraControlComponent.BP_FirstPersonCarCameraControlComponent_C:BlueprintActivate",
}

local TP_CAM_ACTIVATE_HOOKS = {
  "/Game/Core/Game/Vehicles/Drivable/BP_ThirdPersonCarCameraControlComponent.BP_ThirdPersonCarCameraControlComponent_C:BlueprintActivate",
  "Function /Game/Core/Game/Vehicles/Drivable/BP_ThirdPersonCarCameraControlComponent.BP_ThirdPersonCarCameraControlComponent_C:BlueprintActivate",
}

local FOCUS_MODE_START_HOOKS = {
  "/Game/Core/Game/Abilities/Tools/FocusMode/GA_Tool_FocusMode_Aiming.GA_Tool_FocusMode_Aiming_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Tools/FocusMode/GA_Tool_FocusMode_Aiming.GA_Tool_FocusMode_Aiming_C:K2_ActivateAbility",
}

local FOCUS_MODE_END_HOOKS = {
  "/Game/Core/Game/Abilities/Tools/FocusMode/GA_Tool_FocusMode_Aiming.GA_Tool_FocusMode_Aiming_C:K2_OnEndAbility",
  "Function /Game/Core/Game/Abilities/Tools/FocusMode/GA_Tool_FocusMode_Aiming.GA_Tool_FocusMode_Aiming_C:K2_OnEndAbility",
}

local function is_local_player_in_vehicle()
  local ch = UEBridge.GetLocalPlayerCharacter()
  if not UEBridge.IsValidObject(ch) then
    return false
  end
  local ok_drv, drv = UEBridge.SafeInvoke(ch, "GetDrivingVehicle")
  if ok_drv and UEBridge.IsValidObject(drv) then
    return true
  end
  local ok_co, codrv = UEBridge.SafeInvoke(ch, "GetCodrivingVehicle")
  if ok_co and UEBridge.IsValidObject(codrv) then
    return true
  end
  local ok_sit, sitting = UEBridge.SafeInvoke(ch, "IsSittingInsideVehicle")
  if ok_sit and sitting == true then
    return true
  end
  return false
end

local function resolve_minimap_widget(explicit_widget)
  if UEBridge.IsLiveRuntimeObject(explicit_widget) then
    cached_minimap = explicit_widget
    return explicit_widget
  end
  if UEBridge.IsLiveRuntimeObject(cached_minimap) then
    return cached_minimap
  end
  local found = UEBridge.FindLiveWidget("WBP_Minimap_ThirdPerson_C", "WBP_HudLayer_C", "WBP_Minimap_ThirdPerson", MINIMAP_TP_CLASS_PATH)
  if UEBridge.IsLiveRuntimeObject(found) then
    cached_minimap = found
    return found
  end
  return nil
end

local function resolve_speedometer_widget(explicit_widget)
  if UEBridge.IsLiveRuntimeObject(explicit_widget) then
    cached_speedometer = explicit_widget
    return explicit_widget
  end
  if UEBridge.IsLiveRuntimeObject(cached_speedometer) then
    return cached_speedometer
  end
  local found = UEBridge.FindLiveWidget("WBP_Speedometer_C", "WBP_PlayerVehicleHudLayer_C", "WBP_Speedometer", SPEEDOMETER_CLASS_PATH)
  if UEBridge.IsLiveRuntimeObject(found) then
    cached_speedometer = found
    return found
  end
  return nil
end

local function apply_minimap_state(widget, manual_restore, force_in_vehicle)
  if in_minimap_apply or not mod_cfg or not mod_cfg.DrivingHudQoL.Enabled then
    return
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end

  local target = resolve_minimap_widget(widget)
  if not UEBridge.IsValidObject(target) then
    return
  end

  local menu_open, menu_known = UEBridge.IsGameMenuOpen(nil)
  if menu_known and menu_open and manual_restore ~= true then
    return
  end

  local in_vehicle = is_local_player_in_vehicle() or (force_in_vehicle == true and not menu_open)
  local decision = PatrolRules.evaluate_minimap_visibility(state, {
    in_vehicle = in_vehicle,
    manual_restore = manual_restore == true,
  }, mod_cfg.DrivingHudQoL)

  if decision.action == "none" then
    return
  end

  in_minimap_apply = true
  local base_map = UEBridge.SafeGetProperty(target, "WBP_Minimap_Base")
  local retainer = UEBridge.SafeGetProperty(target, "RetainerBox")

  if decision.action == "hide" then
    UEBridge.SafeInvoke(target, "SetVisibility", VISIBILITY_COLLAPSED)
    if UEBridge.IsValidObject(retainer) then
      UEBridge.SafeInvoke(retainer, "SetVisibility", VISIBILITY_COLLAPSED)
    end
    if UEBridge.IsValidObject(base_map) then
      UEBridge.SafeInvoke(base_map, "SetVisibility", VISIBILITY_COLLAPSED)
    end
  elseif decision.action == "show" then
    UEBridge.SafeInvoke(target, "SetVisibility", VISIBILITY_HIT_TEST_INVISIBLE)
    if UEBridge.IsValidObject(retainer) then
      UEBridge.SafeInvoke(retainer, "SetVisibility", VISIBILITY_HIT_TEST_INVISIBLE)
    end
    local active_tp, ok_atp = UEBridge.SafeGetProperty(target, "bIsWidgetActive")
    if not ok_atp or active_tp ~= true then
      UEBridge.SafeInvoke(target, "ActivateWidget")
    end
    if UEBridge.IsValidObject(base_map) then
      UEBridge.SafeInvoke(base_map, "SetVisibility", VISIBILITY_HIT_TEST_INVISIBLE)
      local active_base, ok_ab = UEBridge.SafeGetProperty(base_map, "bIsWidgetActive")
      if not ok_ab or active_base ~= true then
        UEBridge.SafeInvoke(base_map, "ActivateWidget")
      end
      UEBridge.SafeInvoke(base_map, "EnableMinimap", true)
    end
    state.minimap_restore_count = state.minimap_restore_count + 1
    ModLog.Once(
      "qol12_minimap_fp_ok",
      "INFO",
      "DrivingHudQoL kept HUD minimap visible in First-Person vehicle view (WBP_Minimap_ThirdPerson_C)."
    )
  end

  in_minimap_apply = false
end

local function apply_speedometer_state(widget, force_in_vehicle)
  if in_speedo_apply or not mod_cfg or not mod_cfg.DrivingHudQoL.Enabled then
    return
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end

  local target = resolve_speedometer_widget(widget)
  if not UEBridge.IsValidObject(target) then
    return
  end

  local menu_open, menu_known = UEBridge.IsGameMenuOpen(nil)
  if menu_known and menu_open then
    return
  end

  local in_vehicle = is_local_player_in_vehicle() or (force_in_vehicle == true and not menu_open)
  local decision = PatrolRules.evaluate_speedometer_visibility({
    in_vehicle = in_vehicle,
  }, mod_cfg.DrivingHudQoL)

  if not decision.should_show then
    return
  end

  in_speedo_apply = true
  UEBridge.SafeInvoke(target, "SetVisibility", VISIBILITY_HIT_TEST_INVISIBLE)
  state.speedo_restore_count = state.speedo_restore_count + 1
  ModLog.Once(
    "qol12_speedo_fp_ok",
    "INFO",
    "DrivingHudQoL kept HUD speedometer visible in First-Person vehicle view (WBP_Speedometer_C)."
  )
  in_speedo_apply = false
end

local function schedule_minimap_sync(widget, force_in_vehicle)
  apply_minimap_state(widget, false, force_in_vehicle)
  UEBridge.SafeExecuteWithDelay(math.floor(60), function()
    apply_minimap_state(widget, false, force_in_vehicle)
  end)
end

local function schedule_speedo_sync(widget, force_in_vehicle)
  apply_speedometer_state(widget, force_in_vehicle)
  UEBridge.SafeExecuteWithDelay(math.floor(60), function()
    apply_speedometer_state(widget, force_in_vehicle)
  end)
end

local function apply_camera_recenter_setting(cam_comp)
  if not mod_cfg or not mod_cfg.DrivingHudQoL.Enabled then
    return
  end
  local decision = PatrolRules.evaluate_camera_auto_recenter(mod_cfg.DrivingHudQoL)
  if not decision.should_disable or not UEBridge.IsValidObject(cam_comp) then
    return
  end
  if UEBridge.SafeSetProperty(cam_comp, "bEnableAutomaticRecenter", false) then
    ModLog.Once("qol12_cam_recenter", "INFO", "DrivingHudQoL disabled vehicle camera auto-recenter (bEnableAutomaticRecenter = false).")
  end
end

function DrivingHudQoL.toggle_minimap()
  if not mod_cfg or not mod_cfg.DrivingHudQoL.Enabled then
    return
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end
  local hidden = PatrolRules.toggle_minimap_user_override(state, UEBridge.now_sec())
  apply_minimap_state(nil, not hidden, false)
  ModLog.Info("DrivingHudQoL toggled minimap visibility: " .. (hidden and "HIDDEN" or "VISIBLE") .. ".")
end

function DrivingHudQoL.init(cfg)
  mod_cfg = cfg
  state = PatrolRules.create_driving_hud_state()
  cached_minimap = nil
  cached_speedometer = nil
  in_minimap_apply = false
  in_speedo_apply = false

  local sec = cfg.DrivingHudQoL
  if not sec or not sec.Enabled then
    ModLog.Debug("DrivingHudQoL disabled in config.ini.")
    return
  end

  UEBridge.SafeNotifyOnNewObject(MINIMAP_TP_CLASS_PATH, function(obj)
    cached_minimap = obj
  end)

  UEBridge.SafeNotifyOnNewObject(SPEEDOMETER_CLASS_PATH, function(obj)
    cached_speedometer = obj
  end)

  UEBridge.SafeRegisterHook("QOL12.MinimapInit", MINIMAP_INIT_HOOKS, nil, function(self_ctx)
    local w = self_ctx and self_ctx:get() or nil
    if UEBridge.IsLiveRuntimeObject(w) then
      cached_minimap = w
    end
  end)

  UEBridge.SafeRegisterHook("QOL12.MinimapUpdateVis", MINIMAP_UPDATE_VIS_HOOKS, nil, function(self_ctx)
    local w = self_ctx and self_ctx:get() or nil
    schedule_minimap_sync(w, false)
  end)

  UEBridge.SafeRegisterHook("QOL12.MinimapViewMode", MINIMAP_VIEWMODE_HOOKS, nil, function(self_ctx)
    local w = self_ctx and self_ctx:get() or nil
    schedule_minimap_sync(w, false)
    schedule_speedo_sync(nil, false)
  end)

  UEBridge.SafeRegisterHook("QOL12.MinimapVehicleEnter", MINIMAP_ENTER_HOOKS, nil, function(self_ctx)
    local w = self_ctx and self_ctx:get() or nil
    schedule_minimap_sync(w, true)
    schedule_speedo_sync(nil, true)
  end)

  UEBridge.SafeRegisterHook("QOL12.MinimapVehicleExit", MINIMAP_EXIT_HOOKS, nil, function(self_ctx)
    local w = self_ctx and self_ctx:get() or nil
    if state.user_minimap_hidden then
      schedule_minimap_sync(w, false)
    end
  end)

  UEBridge.SafeRegisterHook("QOL12.SpeedoInit", SPEEDO_INIT_HOOKS, nil, function(self_ctx)
    local w = self_ctx and self_ctx:get() or nil
    if UEBridge.IsLiveRuntimeObject(w) then
      cached_speedometer = w
    end
  end)

  UEBridge.SafeRegisterHook("QOL12.SpeedoUpdateVis", SPEEDO_UPDATE_VIS_HOOKS, nil, function(self_ctx)
    local w = self_ctx and self_ctx:get() or nil
    schedule_speedo_sync(w, false)
  end)

  UEBridge.SafeRegisterHook("QOL12.SpeedoViewMode", SPEEDO_VIEWMODE_HOOKS, nil, function(self_ctx)
    local w = self_ctx and self_ctx:get() or nil
    schedule_speedo_sync(w, false)
  end)

  UEBridge.SafeRegisterHook("QOL12.FpCamActivate", FP_CAM_ACTIVATE_HOOKS, nil, function(self_ctx)
    apply_camera_recenter_setting(self_ctx and self_ctx:get() or nil)
    schedule_minimap_sync(nil, true)
    schedule_speedo_sync(nil, true)
  end)

  UEBridge.SafeRegisterHook("QOL12.TpCamActivate", TP_CAM_ACTIVATE_HOOKS, nil, function(self_ctx)
    apply_camera_recenter_setting(self_ctx and self_ctx:get() or nil)
  end)

  if sec.AutoHideMinimapInFocusMode then
    UEBridge.SafeRegisterHook("QOL12.FocusModeStart", FOCUS_MODE_START_HOOKS, nil, function()
      if not is_local_player_in_vehicle() then
        state.user_minimap_hidden = true
        apply_minimap_state(nil, false, false)
      end
    end)
    UEBridge.SafeRegisterHook("QOL12.FocusModeEnd", FOCUS_MODE_END_HOOKS, nil, function()
      if state.user_minimap_hidden then
        state.user_minimap_hidden = false
        apply_minimap_state(nil, true, false)
      end
    end)
  end
end

return DrivingHudQoL
