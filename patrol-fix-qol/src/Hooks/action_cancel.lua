-- QOL-15: Cancel Active Player Action on Native Escape (ClientSafe).
-- Native integration (zero custom keybinds):
--   * Mirrors vanilla CancelCpr (Escape): pressing Escape (GA_OpenPauseMenu_C) while a cancellable
--     player interaction is running (Demand ID / Papers, DUI Test, Frisk/Search, Witness Interview,
--     Accident Report, Apologize, Greet) cleanly cancels the action instead of opening the Pause menu
--     on top of a locked interaction. Pressing Escape again opens the Pause menu normally.
--   * Also integrates with Pause -> Unstuck as a fallback if an interaction ever stalls.
--   * Clean teardown: hides WBP_DocumentHud_C, invokes CheatManager:Ps_CancelInteraction(), calls
--     EndConversation + K2_CancelAbility/K2_EndAbility on the active ability, skips the orphaned
--     voice line (Ps_SkipCurrentDialogue), stops the officer's active AnimMontage, and restores
--     DIM_GameOnly input mode via UEBridge.CanTouchInputMode().
-- Zero FindAllOf scans, zero ReceiveTick hooks.
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local ActionCancel = {}

local mod_cfg = nil
local state = PatrolRules.create_action_cancel_state()
local active_ability_ref = nil
local cached_document_hud = nil

local DOCUMENT_HUD_CLASS = "/Game/Core/Game/GUI/Layers/PlayerCharacter/WBP_DocumentHud.WBP_DocumentHud_C"

local PAUSE_MENU_OPEN_HOOKS = {
  "/Game/Core/Game/Abilities/Base/GA_OpenPauseMenu.GA_OpenPauseMenu_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Base/GA_OpenPauseMenu.GA_OpenPauseMenu_C:K2_ActivateAbility",
}

local CLIENT_RESTART_HOOKS = {
  "/Script/Engine.PlayerController:ClientRestart",
}

-- Verified cancellable interaction ability base classes from Boston-WindowsNoEditor.pak.
-- Note: GA_Demand_ID_C is the parent of GA_Demand_Papers_C and all truck/handcuffed/injured variants.
local TRACKED_ABILITY_SPECS = {
  { id = "DemandId", kind = "documents", path = "/Game/Core/Game/Abilities/Actions/GA_Demand_ID.GA_Demand_ID_C" },
  { id = "DemandIdReport", kind = "documents", path = "/Game/Core/Game/Abilities/Actions/GA_DemandIDAndGiveAccidentReport.GA_DemandIDAndGiveAccidentReport_C" },
  { id = "DuiBase", kind = "dui_or_search", path = "/Game/Core/Game/Abilities/Actions/DUI/GA_DUI_Test_Base.GA_DUI_Test_Base_C" },
  { id = "SearchNpcBase", kind = "dui_or_search", path = "/Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpc_Base.GA_SearchNpc_Base_C" },
  { id = "SearchNpvBase", kind = "dui_or_search", path = "/Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpv_Base.GA_SearchNpv_Base_C" },
  { id = "InterviewCrime", kind = "interview_or_report", path = "/Game/Core/Game/Abilities/Actions/InterviewWitness/GA_InterviewCrimeWitness.GA_InterviewCrimeWitness_C" },
  { id = "InterviewAccident", kind = "interview_or_report", path = "/Game/Core/Game/Abilities/Actions/InterviewWitness/GA_InterviewAccidentWitness.GA_InterviewAccidentWitness_C" },
  { id = "InterviewSingle", kind = "interview_or_report", path = "/Game/Core/Game/Abilities/Actions/InterviewWitness/GA_InterviewAccidentWitness_SingleDriver.GA_InterviewAccidentWitness_SingleDriver_C" },
  { id = "InterviewDomestic", kind = "interview_or_report", path = "/Game/Core/Game/Abilities/Actions/InterviewWitness/GA_InterviewDomesticViolenceWitness.GA_InterviewDomesticViolenceWitness_C" },
  { id = "GiveReport", kind = "interview_or_report", path = "/Game/Core/Game/Abilities/Actions/GA_GiveAccidentReport.GA_GiveAccidentReport_C" },
  { id = "Apologize", kind = "interview_or_report", path = "/Game/Core/Game/Abilities/Actions/GA_ApologizeForAccident.GA_ApologizeForAccident_C" },
  { id = "GreetNpc", kind = "greet", path = "/Game/Core/Game/Abilities/Base/GA_GreetNpc.GA_GreetNpc_C" },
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
  if ok_av and UEBridge.IsValidObject(avatar) then
    return UEBridge.GetFullNameSafe(avatar) == UEBridge.GetFullNameSafe(local_ch)
  end
  local ok_ow, owner = UEBridge.SafeInvoke(ab, "GetOwningActorFromActorInfo")
  if ok_ow and UEBridge.IsValidObject(owner) then
    return UEBridge.GetFullNameSafe(owner) == UEBridge.GetFullNameSafe(local_ch)
  end
  return false
end

local function resolve_document_hud()
  if UEBridge.IsLiveRuntimeObject(cached_document_hud) then
    return cached_document_hud
  end
  local found = UEBridge.FindLiveWidget("WBP_DocumentHud_C", "WBP_PlayerCharacterHud_C", "WBP_DocumentHud", DOCUMENT_HUD_CLASS)
  if UEBridge.IsLiveRuntimeObject(found) then
    cached_document_hud = found
    return found
  end
  return nil
end

local function is_document_hud_displaying()
  local hud = resolve_document_hud()
  if not UEBridge.IsLiveRuntimeObject(hud) then
    return false, nil
  end
  local displaying, ok_d = UEBridge.SafeGetProperty(hud, "bCurrentlyDisplaying")
  if ok_d and displaying == true then
    return true, hud
  end
  return false, hud
end

local function stop_character_active_montage(actor)
  if not UEBridge.IsValidObject(actor) then
    return false
  end
  local mesh = UEBridge.SafeGetProperty(actor, "Mesh")
  if not UEBridge.IsValidObject(mesh) then
    mesh = UEBridge.SafeGetProperty(actor, "BodyMesh")
  end
  if not UEBridge.IsValidObject(mesh) then
    return false
  end
  local ok_ai, anim_inst = UEBridge.SafeInvoke(mesh, "GetAnimInstance")
  if not ok_ai or not UEBridge.IsValidObject(anim_inst) then
    return false
  end
  local ok_m, active_montage = UEBridge.SafeInvoke(anim_inst, "GetCurrentActiveMontage")
  if not ok_m or not UEBridge.IsValidObject(active_montage) then
    return false
  end
  return UEBridge.SafeInvoke(anim_inst, "Montage_Stop", 0.15, active_montage) == true
end

local function execute_action_cancel(decision, pause_ab)
  local actions = {}

  -- 1. Suppress Pause menu opening on this Escape press so Escape acts strictly as Cancel.
  if decision.suppress_pause_menu and UEBridge.IsValidObject(pause_ab) then
    if not UEBridge.SafeInvoke(pause_ab, "K2_CancelAbility") then
      UEBridge.SafeInvoke(pause_ab, "K2_EndAbility")
    end
    actions[#actions + 1] = "SuppressPause"
  end

  -- 2. Hide any on-screen documents (ID / Insurance / Passport / Permit).
  if decision.hide_documents then
    local _, doc_hud = is_document_hud_displaying()
    if UEBridge.IsLiveRuntimeObject(doc_hud) then
      if UEBridge.SafeInvoke(doc_hud, "HandleHideDocuments") then
        actions[#actions + 1] = "HideDocuments"
      end
      UEBridge.SafeInvoke(doc_hud, "CollapseUI")
    end
  end

  -- 3. Invoke native C++ interaction cancellation via CheatManager:Ps_CancelInteraction().
  local pc = UEBridge.GetLocalPlayerController()
  local cm = UEBridge.IsValidObject(pc) and UEBridge.SafeGetProperty(pc, "CheatManager") or nil
  if UEBridge.IsValidObject(cm) then
    if UEBridge.SafeInvoke(cm, "Ps_CancelInteraction") then
      actions[#actions + 1] = "Ps_CancelInteraction"
    end
  end

  -- 4. End/cancel the tracked GameplayAbility cleanly.
  local ab = active_ability_ref
  if UEBridge.IsValidObject(ab) then
    if UEBridge.SafeInvoke(ab, "EndConversation") then
      actions[#actions + 1] = "EndConversation"
    end
    if UEBridge.SafeInvoke(ab, "K2_CancelAbility") then
      actions[#actions + 1] = "K2_CancelAbility"
    elseif UEBridge.SafeInvoke(ab, "K2_EndAbility") then
      actions[#actions + 1] = "K2_EndAbility"
    end
  end
  active_ability_ref = nil

  -- 5. Cut orphaned dialogue voiceover and stop active officer interaction montage.
  if decision.stop_dialogue_and_montage then
    if UEBridge.IsValidObject(cm) then
      if UEBridge.SafeInvoke(cm, "Ps_SkipCurrentDialogue") then
        actions[#actions + 1] = "SkipDialogue"
      end
    end
    local ch = UEBridge.GetLocalPlayerCharacter()
    if UEBridge.IsValidObject(ch) then
      if stop_character_active_montage(ch) then
        actions[#actions + 1] = "MontageStop"
      end
    end
  end

  -- 6. Safety net: if GA_OpenPauseMenu still fired OnShowMenu(true) on the same frame, close it
  --    and restore game input mode once confirmed no other menu is open.
  if decision.suppress_pause_menu then
    UEBridge.SafeExecuteWithDelay(math.floor(70), function()
      local local_pc = UEBridge.GetLocalPlayerController()
      if not UEBridge.IsValidObject(local_pc) then
        return
      end
      local mc = UEBridge.GetMenuController(local_pc)
      if UEBridge.IsValidObject(mc) then
        local ok_sm, showing = UEBridge.SafeInvoke(mc, "IsShowingMenu")
        if ok_sm and showing == true then
          UEBridge.SafeInvoke(mc, "OnShowMenu", false)
        end
      end
      local can_touch = UEBridge.CanTouchInputMode(false, local_pc)
      if can_touch then
        UEBridge.SafeSetProperty(local_pc, "bShowMouseCursor", false)
        UEBridge.SafeInvoke(local_pc, "EnableInput", local_pc)
        local imm = UEBridge.SafeGetProperty(local_pc, "InputModeManagerComponent")
        if UEBridge.IsValidObject(imm) then
          UEBridge.SafeInvoke(imm, "UpdateAndApplyInputMode")
        end
      end
    end)
  end

  PatrolRules.mark_action_cancelled(state, UEBridge.now_sec())
  ModLog.Info(string.format(
    "ActionCancel aborted active action (reason=%s, actions=%s, total=%d).",
    tostring(decision.reason),
    (#actions > 0) and table.concat(actions, ",") or "none",
    state.cancel_count
  ))
end

local function on_pause_menu_pre(self_ctx)
  if not mod_cfg or not mod_cfg.ActionCancel.Enabled or not mod_cfg.ActionCancel.CancelOnEscape then
    return
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end

  local pause_ab = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(pause_ab) or not is_local_player_ability(pause_ab) then
    return
  end

  -- Clear stale ability reference if it became invalid before evaluating.
  if active_ability_ref ~= nil and not UEBridge.IsValidObject(active_ability_ref) then
    active_ability_ref = nil
    PatrolRules.on_cancellable_action_ended(state, nil)
  end

  local pc = UEBridge.GetLocalPlayerController()
  local menu_open, menu_known = UEBridge.IsGameMenuOpen(pc)
  local docs_visible = is_document_hud_displaying()

  local decision = PatrolRules.evaluate_action_cancel(state, {
    from_escape = true,
    menu_already_open = (menu_known and menu_open == true),
    documents_visible = docs_visible,
  }, UEBridge.now_sec(), mod_cfg.ActionCancel)

  if decision.should_cancel then
    execute_action_cancel(decision, pause_ab)
  end
end

function ActionCancel.trigger_manual_cancel()
  if not mod_cfg or not mod_cfg.ActionCancel.Enabled then
    return
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end
  if active_ability_ref ~= nil and not UEBridge.IsValidObject(active_ability_ref) then
    active_ability_ref = nil
    PatrolRules.on_cancellable_action_ended(state, nil)
  end
  local docs_visible = is_document_hud_displaying()
  local decision = PatrolRules.evaluate_action_cancel(state, {
    manual_trigger = true,
    documents_visible = docs_visible,
  }, UEBridge.now_sec(), mod_cfg.ActionCancel)

  if decision.should_cancel then
    execute_action_cancel(decision, nil)
  end
end

function ActionCancel.init(cfg)
  mod_cfg = cfg
  state = PatrolRules.create_action_cancel_state()
  active_ability_ref = nil
  cached_document_hud = nil

  local sec = cfg.ActionCancel
  if not sec or not sec.Enabled then
    ModLog.Debug("ActionCancel disabled in config.ini.")
    return
  end

  UEBridge.SafeNotifyOnNewObject(DOCUMENT_HUD_CLASS, function(obj)
    cached_document_hud = obj
  end)

  for i = 1, #TRACKED_ABILITY_SPECS do
    local spec = TRACKED_ABILITY_SPECS[i]
    local act_hooks = {
      spec.path .. ":K2_ActivateAbility",
      "Function " .. spec.path .. ":K2_ActivateAbility",
    }
    local end_hooks = {
      spec.path .. ":K2_OnEndAbility",
      "Function " .. spec.path .. ":K2_OnEndAbility",
    }

    UEBridge.SafeRegisterHook("QOL15.Start." .. spec.id, act_hooks, function(self_ctx)
      local ab = self_ctx and self_ctx:get() or nil
      if not UEBridge.IsValidObject(ab) or not is_local_player_ability(ab) then
        return
      end
      active_ability_ref = ab
      PatrolRules.on_cancellable_action_started(state, UEBridge.GetFullNameSafe(ab), spec.kind, UEBridge.now_sec())
    end)

    UEBridge.SafeRegisterHook("QOL15.End." .. spec.id, end_hooks, function(self_ctx)
      local ab = self_ctx and self_ctx:get() or nil
      local ab_id = UEBridge.IsValidObject(ab) and UEBridge.GetFullNameSafe(ab) or nil
      if ab_id ~= nil and state.active_ability_id == ab_id then
        active_ability_ref = nil
        PatrolRules.on_cancellable_action_ended(state, ab_id)
      end
    end)
  end

  UEBridge.SafeRegisterHook("QOL15.PauseCancelAction", PAUSE_MENU_OPEN_HOOKS, on_pause_menu_pre)

  UEBridge.SafeRegisterHook("QOL15.ClientRestart", CLIENT_RESTART_HOOKS, nil, function()
    active_ability_ref = nil
    cached_document_hud = nil
    state = PatrolRules.create_action_cancel_state()
  end)

  UEBridge.RegisterNativeUnstuckHandler("ActionCancel.CancelActive", ActionCancel.trigger_manual_cancel)
end

return ActionCancel
