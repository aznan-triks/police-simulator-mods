-- INP-01: On-Foot Input Fix (ClientSafe).
-- Prevents and recovers frozen on-foot mouse clicks after GA_GreetNpc interruption
-- or greet-scoped orphaned UI input mode / cursor visibility on BP_PlayerController_C.
-- Menu state is tracked fail-closed via OnMenuOpenChanged / GetMenuController.
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local InputFix = {}

local state = PatrolRules.create_input_fix_state()
local active_greet_ability = nil
local mod_cfg = nil
local menu_state_known = false
local tracked_menu_open = true

local GREET_ACTIVATE_HOOKS = {
  "/Game/Core/Game/Abilities/Base/GA_GreetNpc.GA_GreetNpc_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Base/GA_GreetNpc.GA_GreetNpc_C:K2_ActivateAbility",
}

local GREET_END_HOOKS = {
  "/Game/Core/Game/Abilities/Base/GA_GreetNpc.GA_GreetNpc_C:K2_OnEndAbility",
  "Function /Game/Core/Game/Abilities/Base/GA_GreetNpc.GA_GreetNpc_C:K2_OnEndAbility",
}

local GREET_MONTAGE_INTERRUPTED_HOOKS = {
  "/Game/Core/Game/Abilities/Base/GA_GreetNpc.GA_GreetNpc_C:OnMontageInterrupted_F3196C7C46556FDCF482CE8359060388",
  "Function /Game/Core/Game/Abilities/Base/GA_GreetNpc.GA_GreetNpc_C:OnMontageInterrupted_F3196C7C46556FDCF482CE8359060388",
}

local GREET_MONTAGE_CANCELLED_HOOKS = {
  "/Game/Core/Game/Abilities/Base/GA_GreetNpc.GA_GreetNpc_C:OnCancelled_F3196C7C46556FDCF482CE8359060388",
  "Function /Game/Core/Game/Abilities/Base/GA_GreetNpc.GA_GreetNpc_C:OnCancelled_F3196C7C46556FDCF482CE8359060388",
}

local MENU_OPEN_CHANGED_PC_HOOKS = {
  "/Script/Boston.PsPlayerController:OnMenuOpenChanged",
  "Function /Script/Boston.PsPlayerController:OnMenuOpenChanged",
  "/Game/Core/Application/BP_PlayerController.BP_PlayerController_C:OnMenuOpenChanged",
}

local MENU_OPEN_CHANGED_COMP_HOOKS = {
  "/Game/Core/Application/BP_MenuControllerComponent.BP_MenuControllerComponent_C:NotifyMenuStateChanged",
  "Function /Game/Core/Application/BP_MenuControllerComponent.BP_MenuControllerComponent_C:NotifyMenuStateChanged",
  "/Script/Boston.MenuControllerComponent:OnMenuOpenChanged",
  "Function /Script/Boston.MenuControllerComponent:OnMenuOpenChanged",
}

local function apply_recovery(decision)
  local cfg = mod_cfg.OnFootInputFix
  local allowed, role, deny_reason = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    ModLog.Once("inp_denied:" .. deny_reason, "DEBUG", "OnFootInputFix skipped (" .. deny_reason .. ", role=" .. role .. ").")
    return
  end

  if decision.cancel_greet and UEBridge.IsValidObject(active_greet_ability) then
    local ended = UEBridge.SafeInvoke(active_greet_ability, "K2_EndAbility")
    if not ended then
      UEBridge.SafeInvoke(active_greet_ability, "K2_CancelAbility")
    end
    active_greet_ability = nil
  end

  local pc = UEBridge.GetLocalPlayerController()
  local restored_input = false
  if decision.restore_input_mode and UEBridge.IsValidObject(pc) then
    local can_touch, input_reason = UEBridge.CanTouchInputMode(false, pc)
    if can_touch then
      UEBridge.SafeSetProperty(pc, "bShowMouseCursor", false)
      UEBridge.SafeInvoke(pc, "EnableInput", pc)

      local default_mode = UEBridge.SafeGetProperty(pc, "DefaultInputMode")
      if not UEBridge.IsValidObject(default_mode) then
        local ok_dim, dim = pcall(StaticFindObject, "/Game/Core/Application/GUI/InputModes/DIM_GameOnly.DIM_GameOnly")
        if ok_dim and UEBridge.IsValidObject(dim) then
          default_mode = dim
        end
      end

      local imm = UEBridge.SafeGetProperty(pc, "InputModeManagerComponent")
      if UEBridge.IsValidObject(imm) and UEBridge.IsValidObject(default_mode) then
        local applied = UEBridge.SafeInvoke(imm, "UpdateAndApplyInputMode")
        if not applied then
          UEBridge.SafeSetProperty(imm, "LastAppliedInputMode", default_mode)
        end
      end
      restored_input = true
    else
      ModLog.Debug("OnFootInputFix kept mouse cursor untouched (" .. tostring(input_reason) .. ").")
    end
  end

  PatrolRules.mark_input_recovered(state, UEBridge.now_sec())
  ModLog.Info(string.format(
    "OnFootInputFix recovered controls (reason=%s, restoreGameOnly=%s, total=%d).",
    tostring(decision.reason),
    tostring(restored_input),
    state.recovery_count
  ))
end

local function is_player_on_foot()
  local ch = UEBridge.GetLocalPlayerCharacter()
  if not UEBridge.IsValidObject(ch) then
    return false
  end
  local ok, veh = UEBridge.SafeInvoke(ch, "GetDrivingVehicle")
  if ok and UEBridge.IsValidObject(veh) then
    return false
  end
  return true
end

local function on_menu_open_changed(_, is_open_param)
  if is_open_param ~= nil then
    local ok_b, val = pcall(function()
      return is_open_param:get()
    end)
    if ok_b and type(val) == "boolean" then
      tracked_menu_open = val
      menu_state_known = true
    end
  end
end

-- Fail-closed menu check: default any_menu_open = true unless BP_MenuControllerComponent_C
-- positively confirms no menu/map/popup is open.
local function is_cursor_stuck_without_menu()
  local pc = UEBridge.GetLocalPlayerController()
  if not UEBridge.IsValidObject(pc) then
    return false, true
  end
  local show_cursor = UEBridge.SafeGetProperty(pc, "bShowMouseCursor")
  if show_cursor ~= true then
    return false, false
  end

  local any_menu_open = true
  local menu_open, known = UEBridge.IsGameMenuOpen(pc)
  if known then
    any_menu_open = menu_open
  elseif menu_state_known and tracked_menu_open == false then
    any_menu_open = false
  end
  return true, any_menu_open
end

local function run_watchdog_step()
  if not mod_cfg or not mod_cfg.OnFootInputFix.Enabled then
    return
  end
  -- Fast no-op during normal gameplay when no greet is active and opt-in orphan cursor recovery is off.
  if not state.greet_active and not mod_cfg.OnFootInputFix.AutoRecoverOrphanCursor then
    return
  end
  local now = UEBridge.now_sec()
  local cursor_stuck, any_menu_open = is_cursor_stuck_without_menu()
  local decision = PatrolRules.evaluate_greet_lock(state, {
    on_foot = is_player_on_foot(),
    cursor_stuck_visible = cursor_stuck,
    any_menu_open = any_menu_open,
  }, now, mod_cfg.OnFootInputFix)

  if decision.should_recover then
    apply_recovery(decision)
  end
end

local function handle_greet_interrupted()
  if not mod_cfg or not mod_cfg.OnFootInputFix.Enabled then
    return
  end
  local decision = PatrolRules.evaluate_greet_lock(
    state,
    { tool_switched = true },
    UEBridge.now_sec(),
    mod_cfg.OnFootInputFix
  )
  if decision.should_recover then
    apply_recovery(decision)
  end
end

function InputFix.trigger_manual_recovery()
  if not mod_cfg or not mod_cfg.OnFootInputFix.Enabled then
    return
  end
  local decision = PatrolRules.evaluate_greet_lock(state, { manual_trigger = true }, UEBridge.now_sec(), mod_cfg.OnFootInputFix)
  if decision.should_recover then
    apply_recovery(decision)
  else
    ModLog.Debug("Manual input recovery skipped: " .. tostring(decision.reason))
  end
end

function InputFix.init(cfg)
  mod_cfg = cfg
  state = PatrolRules.create_input_fix_state()
  active_greet_ability = nil
  menu_state_known = false
  tracked_menu_open = true

  local sec = cfg.OnFootInputFix
  if not sec.Enabled then
    ModLog.Debug("OnFootInputFix disabled in config.ini.")
    return
  end

  UEBridge.SafeRegisterHook("INP01.GreetActivate", GREET_ACTIVATE_HOOKS, function(self_ctx)
    local ability = self_ctx:get()
    if UEBridge.IsValidObject(ability) then
      active_greet_ability = ability
      PatrolRules.on_greet_started(state, UEBridge.now_sec())
      ModLog.Debug("GA_GreetNpc activated; timeout watchdog armed.")
    end
  end)

  UEBridge.SafeRegisterHook("INP01.GreetEnd", GREET_END_HOOKS, function()
    active_greet_ability = nil
    PatrolRules.on_greet_ended(state, UEBridge.now_sec())
    ModLog.Debug("GA_GreetNpc ended cleanly.")
  end)

  UEBridge.SafeRegisterHook("INP01.GreetMontageInterrupted", GREET_MONTAGE_INTERRUPTED_HOOKS, handle_greet_interrupted)
  UEBridge.SafeRegisterHook("INP01.GreetMontageCancelled", GREET_MONTAGE_CANCELLED_HOOKS, handle_greet_interrupted)

  UEBridge.SafeRegisterHook("INP01.MenuOpenChangedPC", MENU_OPEN_CHANGED_PC_HOOKS, on_menu_open_changed)
  UEBridge.SafeRegisterHook("INP01.MenuOpenChangedComp", MENU_OPEN_CHANGED_COMP_HOOKS, on_menu_open_changed)

  UEBridge.RegisterNativeUnstuckHandler("OnFootInputFix.Recover", InputFix.trigger_manual_recovery)

  local interval_ms = math.max(50, math.floor(cfg.Performance.WatchdogIntervalMs))
  UEBridge.StartLoop("OnFootInputFix.Watchdog", interval_ms, run_watchdog_step)
end

return InputFix
