-- INP-03: Quick Repair + Pause Menu Deadlock Guard (ClientSafe, with optional Host garage cleanup).
-- Prevents the input freeze caused by opening GA_OpenPauseMenu_C during GA_VehicleControlOperationQuickRepair_C
-- (DrivingLock / ObjectLock / bLockedInteraction / bIsEnteringOrExitingGarage deadlock).
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local QuickRepairGuard = {}

local mod_cfg = nil
local state = PatrolRules.create_quick_repair_state()
local active_quick_repair = nil
local last_quick_repair = nil
local last_garage = nil

local QUICK_REPAIR_START_HOOKS = {
  "/Game/Core/Game/Abilities/PatrolCar/GA_VehicleControlOperationQuickRepair.GA_VehicleControlOperationQuickRepair_C:PerformVehicleControlOperation",
  "Function /Game/Core/Game/Abilities/PatrolCar/GA_VehicleControlOperationQuickRepair.GA_VehicleControlOperationQuickRepair_C:PerformVehicleControlOperation",
  "/Game/Core/Game/Abilities/PatrolCar/GA_VehicleControlOperationQuickRepair.GA_VehicleControlOperationQuickRepair_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/PatrolCar/GA_VehicleControlOperationQuickRepair.GA_VehicleControlOperationQuickRepair_C:K2_ActivateAbility",
}

local QUICK_REPAIR_END_HOOKS = {
  "/Game/Core/Game/Abilities/PatrolCar/GA_VehicleControlOperationQuickRepair.GA_VehicleControlOperationQuickRepair_C:K2_OnEndAbility",
  "Function /Game/Core/Game/Abilities/PatrolCar/GA_VehicleControlOperationQuickRepair.GA_VehicleControlOperationQuickRepair_C:K2_OnEndAbility",
}

local PAUSE_MENU_OPEN_HOOKS = {
  "/Game/Core/Game/Abilities/Base/GA_OpenPauseMenu.GA_OpenPauseMenu_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Base/GA_OpenPauseMenu.GA_OpenPauseMenu_C:K2_ActivateAbility",
}

local function is_local_player_ability(ab)
  if not UEBridge.IsValidObject(ab) then
    return false
  end
  local local_ch = UEBridge.GetLocalPlayerCharacter()
  if not UEBridge.IsValidObject(local_ch) then
    return false
  end
  local ok_av, avatar = UEBridge.SafeInvoke(ab, "GetAvatarActorFromActorInfo")
  if not ok_av or not UEBridge.IsValidObject(avatar) then
    return false
  end
  local av_name = UEBridge.GetFullNameSafe(avatar)
  if av_name == UEBridge.GetFullNameSafe(local_ch) then
    return true
  end
  local ok_veh, local_veh = UEBridge.SafeInvoke(local_ch, "GetDrivingVehicle")
  if ok_veh and UEBridge.IsValidObject(local_veh) and av_name == UEBridge.GetFullNameSafe(local_veh) then
    return true
  end
  return false
end

local function inspect_stuck_locks()
  local locked_interaction = false
  local driving_lock_active = false
  local entering_garage = false

  local ab = UEBridge.IsValidObject(active_quick_repair) and active_quick_repair or last_quick_repair
  if UEBridge.IsValidObject(ab) then
    local li, ok_li = UEBridge.SafeGetProperty(ab, "bLockedInteraction")
    if ok_li and li == true then
      locked_interaction = true
    end
    local eg, ok_eg = UEBridge.SafeGetProperty(ab, "bIsEnteringOrExitingGarage")
    if ok_eg and eg == true then
      entering_garage = true
    end
    local dl, ok_dl = UEBridge.SafeGetProperty(ab, "DrivingLock")
    if ok_dl and dl == true then
      driving_lock_active = true
    end
  end

  local ch = UEBridge.GetLocalPlayerCharacter()
  if UEBridge.IsValidObject(ch) then
    local ch_eg, ok_ch_eg = UEBridge.SafeGetProperty(ch, "bIsEnteringOrExitingGarage")
    if ok_ch_eg and ch_eg == true then
      entering_garage = true
    end
    local ch_dl, ok_ch_dl = UEBridge.SafeGetProperty(ch, "DrivingLock")
    if ok_ch_dl and ch_dl == true then
      driving_lock_active = true
    end
  end

  return locked_interaction, driving_lock_active, entering_garage
end

local function release_quick_repair_locks(decision)
  if decision.cancel_quick_repair and UEBridge.IsValidObject(active_quick_repair) then
    local cancelled = UEBridge.SafeInvoke(active_quick_repair, "K2_CancelAbility")
    if not cancelled then
      UEBridge.SafeInvoke(active_quick_repair, "K2_EndAbility")
    end
    active_quick_repair = nil
  end

  local ab = UEBridge.IsValidObject(active_quick_repair) and active_quick_repair or last_quick_repair
  if UEBridge.IsValidObject(ab) then
    UEBridge.SafeSetProperty(ab, "bLockedInteraction", false)
    UEBridge.SafeInvoke(ab, "UnlockInteraction")
    UEBridge.SafeSetProperty(ab, "bIsEnteringOrExitingGarage", false)
  end

  local ch = UEBridge.GetLocalPlayerCharacter()
  if UEBridge.IsValidObject(ch) then
    UEBridge.SafeSetProperty(ch, "bIsEnteringOrExitingGarage", false)
    local dl, ok_dl = UEBridge.SafeGetProperty(ch, "DrivingLock")
    if ok_dl and type(dl) == "boolean" and dl == true then
      UEBridge.SafeSetProperty(ch, "DrivingLock", false)
    end
    local ol, ok_ol = UEBridge.SafeGetProperty(ch, "ObjectLock")
    if ok_ol and type(ol) == "boolean" and ol == true then
      UEBridge.SafeSetProperty(ch, "ObjectLock", false)
    end
  end

  local pc = UEBridge.GetLocalPlayerController()
  if UEBridge.IsValidObject(pc) then
    local can_touch = UEBridge.CanTouchInputMode(false, pc)
    if can_touch then
      UEBridge.SafeInvoke(pc, "EnableInput", pc)
    end
  end

  if decision.clear_garage_occupant and UEBridge.IsValidObject(last_garage) then
    if UEBridge.CanRunModule("HostAuthoritative", mod_cfg) then
      UEBridge.SafeInvoke(last_garage, "ClearGarageOccupant")
    end
  end

  PatrolRules.mark_quick_repair_recovered(state, UEBridge.now_sec())
  ModLog.Info(string.format(
    "QuickRepairGuard released stuck Quick Repair locks (reason=%s, clearGarage=%s, total=%d).",
    tostring(decision.reason),
    tostring(decision.clear_garage_occupant),
    state.stuck_recovery_count
  ))
end

local function on_quick_repair_start(self_ctx)
  if not mod_cfg or not mod_cfg.QuickRepairGuard.Enabled then
    return
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end
  local ab = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(ab) or not is_local_player_ability(ab) then
    return
  end
  active_quick_repair = ab
  last_quick_repair = ab
  local garage = UEBridge.SafeGetProperty(ab, "Garage")
  if UEBridge.IsValidObject(garage) then
    last_garage = garage
  end
  PatrolRules.on_quick_repair_started(state, UEBridge.now_sec())
  ModLog.Debug("QuickRepairGuard armed pause deadlock protection for GA_VehicleControlOperationQuickRepair.")
end

local function on_quick_repair_end(self_ctx)
  if not mod_cfg or not mod_cfg.QuickRepairGuard.Enabled then
    return
  end
  local ab = self_ctx and self_ctx:get() or nil
  if UEBridge.IsValidObject(ab) and not is_local_player_ability(ab) then
    return
  end
  if UEBridge.IsValidObject(ab) then
    last_quick_repair = ab
  end
  active_quick_repair = nil
  PatrolRules.on_quick_repair_ended(state, UEBridge.now_sec())
  ModLog.Debug("QuickRepairGuard observed GA_VehicleControlOperationQuickRepair end.")
end

local function on_pause_menu_open(self_ctx)
  if not mod_cfg or not mod_cfg.QuickRepairGuard.Enabled then
    return
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end
  local pause_ab = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(pause_ab) then
    return
  end

  local now = UEBridge.now_sec()
  local decision = PatrolRules.should_block_pause_during_quick_repair(state, now, mod_cfg.QuickRepairGuard)
  if decision.should_block then
    local cancelled = UEBridge.SafeInvoke(pause_ab, "K2_CancelAbility")
    if not cancelled then
      UEBridge.SafeInvoke(pause_ab, "K2_EndAbility")
    end
    PatrolRules.mark_quick_repair_pause_blocked(state)
    ModLog.Info(string.format(
      "QuickRepairGuard blocked GA_OpenPauseMenu during Quick Repair to prevent input freeze (elapsed=%.1fs, total=%d).",
      tonumber(decision.elapsed_sec) or 0.0,
      state.blocked_pause_count
    ))
  end
end

local function run_watchdog_step()
  if not mod_cfg or not mod_cfg.QuickRepairGuard.Enabled or not mod_cfg.QuickRepairGuard.AutoReleaseStuckLocks then
    return
  end
  local now = UEBridge.now_sec()
  -- Fast no-op when Quick Repair is neither active nor recently ended.
  if not state.quick_repair_active and (now - (state.ended_at or -1e9)) > 10.0 then
    return
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end

  local locked_interaction, driving_lock_active, entering_garage = inspect_stuck_locks()
  local host_allowed = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  local decision = PatrolRules.evaluate_quick_repair_watchdog(state, {
    locked_interaction = locked_interaction,
    driving_lock_active = driving_lock_active,
    entering_or_exiting_garage = entering_garage,
    is_host = host_allowed == true,
  }, now, mod_cfg.QuickRepairGuard)

  if decision.should_recover then
    release_quick_repair_locks(decision)
  end
end

function QuickRepairGuard.init(cfg)
  mod_cfg = cfg
  state = PatrolRules.create_quick_repair_state()
  active_quick_repair = nil
  last_quick_repair = nil
  last_garage = nil

  local sec = cfg.QuickRepairGuard
  if not sec.Enabled then
    ModLog.Debug("QuickRepairGuard disabled in config.ini.")
    return
  end

  UEBridge.SafeRegisterHook("INP03.QuickRepairStart", QUICK_REPAIR_START_HOOKS, on_quick_repair_start)
  UEBridge.SafeRegisterHook("INP03.QuickRepairEnd", QUICK_REPAIR_END_HOOKS, on_quick_repair_end)
  UEBridge.SafeRegisterHook("INP03.PauseMenuOpen", PAUSE_MENU_OPEN_HOOKS, on_pause_menu_open)

  local interval_ms = math.max(250, math.floor(cfg.Performance.WatchdogIntervalMs or 500))
  UEBridge.StartLoop("QuickRepairGuard.Watchdog", interval_ms, run_watchdog_step)
end

return QuickRepairGuard
