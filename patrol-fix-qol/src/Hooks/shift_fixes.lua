-- SHF-01 (Shift Resume Fix), SHF-02 / QOL-03 (Shift End Fix & Clean Manual Shift End),
-- SHF-03 (Duration Selector UI Sync, ClientSafe), and SHF-06 (Missing Patrol Car Garage Recovery, HostAuthoritative).
-- Uses only confirmed Boston symbols (Ps_EnterGameFlowState, HandleShiftEnded,
-- Server_RequestToEndShift, bWasActiveShiftResumed, ActiveShiftData,
-- SetShiftDurationSelectorToPrefferedSetting, ClearGarageOccupant).
-- Network scope: HostAuthoritative (SHF-03 UI sync and local terminal cleanup are ClientSafe).
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local ShiftFixes = {}

local mod_cfg = nil
local level_loaded_at = 0
local shift_end_state = PatrolRules.create_shift_end_state()
local cached_shift_end_ability = nil
local last_precinct = nil

local GAMESTATE_FLOW_HOOKS = {
  "/Game/Core/Application/BP_GameState.BP_GameState_C:OnGameFlowStateChangedEvent_Event",
  "Function /Game/Core/Application/BP_GameState.BP_GameState_C:OnGameFlowStateChangedEvent_Event",
  "/Game/Core/Application/BP_GameState.BP_GameState_C:OnGameFlowStateChanged",
  "Function /Game/Core/Application/BP_GameState.BP_GameState_C:OnGameFlowStateChanged",
}

local GAMESTATE_SHIFT_STARTED_HOOKS = {
  "/Game/Core/Application/BP_GameState.BP_GameState_C:HandleShiftStarted",
  "Function /Game/Core/Application/BP_GameState.BP_GameState_C:HandleShiftStarted",
}

local GAMESTATE_SHIFT_ENDED_HOOKS = {
  "/Game/Core/Application/BP_GameState.BP_GameState_C:HandleShiftDutyEnded",
  "Function /Game/Core/Application/BP_GameState.BP_GameState_C:HandleShiftDutyEnded",
}

local GAMESTATE_OVERTIME_TICK_HOOKS = {
  "/Game/Core/Application/BP_GameState.BP_GameState_C:HandleShiftDutyOverTimerTick",
  "Function /Game/Core/Application/BP_GameState.BP_GameState_C:HandleShiftDutyOverTimerTick",
}

local GAMESTATE_SHIFTOVER_FEEDBACK_HOOKS = {
  "/Game/Core/Application/BP_GameState.BP_GameState_C:CreateShiftOverFeedback",
  "Function /Game/Core/Application/BP_GameState.BP_GameState_C:CreateShiftOverFeedback",
}

local SITDOWN_ACTIVATE_HOOKS = {
  "/Game/Core/Game/Abilities/Base/GA_SitDownToWriteShiftEndReport.GA_SitDownToWriteShiftEndReport_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Base/GA_SitDownToWriteShiftEndReport.GA_SitDownToWriteShiftEndReport_C:K2_ActivateAbility",
}

local SITDOWN_REQUEST_END_HOOKS = {
  "/Game/Core/Game/Abilities/Base/GA_SitDownToWriteShiftEndReport.GA_SitDownToWriteShiftEndReport_C:HandleShiftEnded",
  "Function /Game/Core/Game/Abilities/Base/GA_SitDownToWriteShiftEndReport.GA_SitDownToWriteShiftEndReport_C:HandleShiftEnded",
  "/Game/Core/Game/Abilities/Base/GA_SitDownToWriteShiftEndReport.GA_SitDownToWriteShiftEndReport_C:Server_RequestToEndShift",
  "Function /Game/Core/Game/Abilities/Base/GA_SitDownToWriteShiftEndReport.GA_SitDownToWriteShiftEndReport_C:Server_RequestToEndShift",
}

local TERMINAL_CAN_INTERACT_HOOKS = {
  "/Game/Core/Game/Abilities/Base/GA_InteractPrecinctTerminal.GA_InteractPrecinctTerminal_C:CanInteractWith",
  "Function /Game/Core/Game/Abilities/Base/GA_InteractPrecinctTerminal.GA_InteractPrecinctTerminal_C:CanInteractWith",
}

local WAITING_END_SHIFT_HOOKS = {
  "/Game/Core/Game/GUI/Shift/WBP_WaitingForPlayerToEndShift.WBP_WaitingForPlayerToEndShift_C:HandlePlayerUpdatedEndShiftRequest",
  "Function /Game/Core/Game/GUI/Shift/WBP_WaitingForPlayerToEndShift.WBP_WaitingForPlayerToEndShift_C:HandlePlayerUpdatedEndShiftRequest",
}

local WRITING_REPORTS_ACTIVATE_HOOKS = {
  "/Game/Core/Game/GUI/Computer/WritingReports/WBP_WritingReports_App.WBP_WritingReports_App_C:HandleActivateWidget",
  "Function /Game/Core/Game/GUI/Computer/WritingReports/WBP_WritingReports_App.WBP_WritingReports_App_C:HandleActivateWidget",
}

local SHIFT_END_REPORT_ACTIVATE_HOOKS = {
  "/Game/Core/Game/GUI/Computer/WritingReports/ShiftReport/WBP_ShiftEndReport.WBP_ShiftEndReport_C:HandleActivateWidget",
  "Function /Game/Core/Game/GUI/Computer/WritingReports/ShiftReport/WBP_ShiftEndReport.WBP_ShiftEndReport_C:HandleActivateWidget",
}

local CLIENT_RECEIVED_SHIFT_REPORT_HOOKS = {
  "/Script/Boston.PsPlayerController:Client_NotifyReceivedShiftEndReport",
  "Function /Script/Boston.PsPlayerController:Client_NotifyReceivedShiftEndReport",
}

local WRITING_REPORTS_CLASS_PATH = "/Game/Core/Game/GUI/Computer/WritingReports/WBP_WritingReports_App.WBP_WritingReports_App_C"
local SHIFT_END_REPORT_CLASS_PATH = "/Game/Core/Game/GUI/Computer/WritingReports/ShiftReport/WBP_ShiftEndReport.WBP_ShiftEndReport_C"
local cached_writing_reports_app = nil
local cached_shift_end_report = nil

local CLIENT_RESTART_HOOKS = {
  "/Script/Engine.PlayerController:ClientRestart",
}

local SHIFT_DURATION_SELECTOR_HOOKS = {
  "/Game/Core/Game/GUI/Shift/WBP_ShiftSelectionPopup.WBP_ShiftSelectionPopup_C:SetShiftDurationSelectorToPrefferedSetting",
  "Function /Game/Core/Game/GUI/Shift/WBP_ShiftSelectionPopup.WBP_ShiftSelectionPopup_C:SetShiftDurationSelectorToPrefferedSetting",
}

local PRECINCT_CLASS_PATH = "/Game/Core/Game/Shift/BP_Precinct.BP_Precinct_C"

local function detect_flow_state_name(gs)
  if not UEBridge.IsValidObject(gs) then
    return ""
  end
  local flow_svc = UEBridge.SafeGetProperty(gs, "GameFlowService")
  if UEBridge.IsValidObject(flow_svc) then
    local ok, current_val = UEBridge.SafeInvoke(flow_svc, "GetCurrentGameFlowState")
    if ok and current_val ~= nil then
      local full = UEBridge.IsValidObject(current_val) and UEBridge.GetFullNameSafe(current_val) or UEBridge.ToNameString(current_val)
      if full:find("ReturnToPrecinct", 1, true) then
        return "ReturnToPrecinct"
      elseif full:find("Debrief", 1, true) then
        return "Debrief"
      elseif full:find("ShiftDuty", 1, true) then
        return "ShiftDuty"
      elseif full:find("ShiftSelection", 1, true) then
        return "ShiftSelection"
      end
    end
  end
  local rtp = UEBridge.SafeGetProperty(gs, "ReturnToPrecinctStateObj")
  if UEBridge.IsValidObject(rtp) then
    local is_active = UEBridge.SafeGetProperty(rtp, "bIsActive")
    if is_active == true then
      return "ReturnToPrecinct"
    end
  end
  return ""
end

local function detect_is_open_patrol(gs)
  if not UEBridge.IsValidObject(gs) then
    return false
  end
  local val, ok = UEBridge.SafeGetProperty(gs, "bIsOpenPatrol")
  if ok and type(val) == "boolean" then
    return val
  end
  for _, info_prop in ipairs({ "ActiveShiftData", "CurrentShiftInfo", "ShiftInfo", "ActiveShiftInfo" }) do
    local info, ok_i = UEBridge.SafeGetProperty(gs, info_prop)
    if ok_i and info ~= nil then
      local ok_read, is_open = pcall(function()
        if type(info.bIsOpenPatrol) == "boolean" then
          return info.bIsOpenPatrol
        end
        local mode_str = UEBridge.ToNameString(info.ShiftType or info.PatrolMode or info.ShiftMode)
        if mode_str ~= "" and string.lower(mode_str):find("open", 1, true) then
          return true
        end
        return nil
      end)
      if ok_read and type(is_open) == "boolean" then
        return is_open
      end
    end
  end
  return false
end

local function detect_is_foot_patrol(gs)
  if not UEBridge.IsValidObject(gs) then
    return false
  end
  local info, ok_i = UEBridge.SafeGetProperty(gs, "ActiveShiftData")
  if ok_i and info ~= nil then
    local ok_r, is_foot = pcall(function()
      local s = UEBridge.ToNameString(info.ShiftType or info.PatrolMode)
      return s ~= "" and string.lower(s):find("foot", 1, true) ~= nil
    end)
    if ok_r and type(is_foot) == "boolean" then
      return is_foot
    end
  end
  return false
end

-- SHF-03 (ClientSafe UI): Resynchronize CarPatrolDurationIdx / FootPatrolDurationIdx on WBP_ShiftSelectionPopup_C.
local function on_shift_duration_selector_post(self_ctx)
  if not mod_cfg or not mod_cfg.ShiftQoL.Enabled or not mod_cfg.ShiftQoL.FixDurationSelector then
    return
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end
  local popup = self_ctx:get()
  if not UEBridge.IsValidObject(popup) then
    return
  end

  local selector = UEBridge.SafeGetProperty(popup, "WBP_ShiftDurationSelector")
  if not UEBridge.IsValidObject(selector) then
    return
  end

  local preset_count = 0
  local durations, ok_d = UEBridge.SafeGetProperty(selector, "Durations")
  if ok_d and durations ~= nil then
    local ok_n, n = pcall(function()
      return durations:GetArrayNum()
    end)
    if ok_n and type(n) == "number" and n > 0 then
      preset_count = n
    end
  end
  if preset_count == 0 then
    local max_idx, ok_m = UEBridge.SafeGetProperty(selector, "MaxIndex")
    if ok_m and type(max_idx) == "number" and max_idx >= 0 then
      preset_count = math.floor(max_idx) + 1
    end
  end
  if preset_count < 1 then
    return
  end

  local car_idx = UEBridge.SafeGetProperty(popup, "CarPatrolDurationIdx")
  local foot_idx = UEBridge.SafeGetProperty(popup, "FootPatrolDurationIdx")
  local cur_idx = UEBridge.SafeGetProperty(selector, "CurrentIndex")

  local is_foot_popup = false
  local st, ok_st = UEBridge.SafeGetProperty(popup, "ShiftType")
  if ok_st and st ~= nil then
    if type(st) == "number" then
      -- EShiftType::FootPatrol == 0
      is_foot_popup = (st == 0)
    else
      local st_str = string.lower(UEBridge.ToNameString(st))
      is_foot_popup = (st_str:find("foot", 1, true) ~= nil)
    end
  end

  local decision = PatrolRules.evaluate_shift_duration_selector({
    current_idx = cur_idx,
    preset_count = preset_count,
    car_idx = car_idx,
    foot_idx = foot_idx,
    is_foot_patrol = is_foot_popup,
  }, mod_cfg.ShiftQoL)

  if not decision.should_resync then
    return
  end

  if decision.fix_preferred_idx then
    if type(car_idx) == "number" and (car_idx < 0 or car_idx >= preset_count) then
      UEBridge.SafeSetProperty(popup, "CarPatrolDurationIdx", decision.target_idx)
    end
    if type(foot_idx) == "number" and (foot_idx < 0 or foot_idx >= preset_count) then
      UEBridge.SafeSetProperty(popup, "FootPatrolDurationIdx", decision.target_idx)
    end
  end

  UEBridge.SafeSetProperty(selector, "CurrentIndex", decision.target_idx)
  UEBridge.SafeInvoke(selector, "UpdateSelection")
  ModLog.Info(string.format(
    "ShiftQoL (SHF-03) resynced shift duration selector to index %d (presets=%d, reason=%s).",
    decision.target_idx,
    preset_count,
    tostring(decision.reason)
  ))
end

-- SHF-06 (HostAuthoritative): Clear residual garage occupant lock if no patrol car spawned at shift start.
local function check_missing_patrol_car_on_shift_start(gs)
  if not mod_cfg or not mod_cfg.ShiftQoL.Enabled or not mod_cfg.ShiftQoL.RecoverMissingPatrolCar then
    return
  end
  local allowed, role = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  if not allowed then
    return
  end

  local patrol_car = UEBridge.FindFirstCached("BP_PlayerPatrolCar_C")
  if not UEBridge.IsValidObject(patrol_car) then
    patrol_car = UEBridge.FindFirstCached("PlayerPatrolVehicle")
  end
  local has_car = UEBridge.IsValidObject(patrol_car)
  local is_foot = detect_is_foot_patrol(gs)

  -- AGarage ("Garage") owns GetGarageOccupant / ClearGarageOccupant (confirmed via GA_InteractEnterGarageDoor).
  local ch = UEBridge.GetLocalPlayerCharacter()
  local garage = UEBridge.IsValidObject(ch) and UEBridge.SafeGetProperty(ch, "OccupiedGarage") or nil
  if not UEBridge.IsValidObject(garage) then
    garage = UEBridge.FindFirstCached("Garage")
  end
  local precinct = UEBridge.IsValidObject(last_precinct) and last_precinct or UEBridge.FindFirstCached("BP_Precinct_C")
  local has_occupant = false
  if UEBridge.IsValidObject(garage) then
    local ok_occ, occ = UEBridge.SafeInvoke(garage, "GetGarageOccupant")
    if ok_occ and UEBridge.IsValidObject(occ) then
      has_occupant = true
    end
  elseif UEBridge.IsValidObject(precinct) then
    local ok_occ, occ = UEBridge.SafeInvoke(precinct, "GetGarageOccupant")
    if ok_occ and UEBridge.IsValidObject(occ) then
      has_occupant = true
    end
  end

  local decision = PatrolRules.evaluate_missing_patrol_car_recovery({
    is_host = true,
    is_foot_patrol = is_foot,
    has_patrol_car = has_car,
    has_garage_occupant = has_occupant,
  }, mod_cfg.ShiftQoL)

  if not decision.should_clear_garage then
    return
  end

  local cleared = false
  if UEBridge.IsValidObject(garage) then
    cleared = UEBridge.SafeInvoke(garage, "ClearGarageOccupant") == true
  end
  if not cleared and UEBridge.IsValidObject(precinct) then
    cleared = UEBridge.SafeInvoke(precinct, "ClearGarageOccupant") == true
  end

  ModLog.Info(string.format(
    "ShiftQoL (SHF-06) checked missing patrol car at shift start (reason=%s, clearedGarageOccupant=%s).",
    tostring(decision.reason),
    tostring(cleared)
  ))
end

local function schedule_patrol_car_check(gs)
  if not mod_cfg or not mod_cfg.ShiftQoL.Enabled or not mod_cfg.ShiftQoL.RecoverMissingPatrolCar then
    return
  end
  local delay_ms = math.max(500, math.floor((mod_cfg.ShiftQoL.PatrolCarCheckDelaySec or 4.0) * 1000))
  UEBridge.SafeExecuteWithDelay(delay_ms, function()
    check_missing_patrol_car_on_shift_start(gs)
  end)
end

local function clear_stale_overtime_timer(gs)
  if not UEBridge.IsValidObject(gs) then
    return
  end
  UEBridge.SafeSetProperty(gs, "bEndingShiftLate", false)
  local timer_handle = UEBridge.SafeGetProperty(gs, "ShiftOverFeedbackTimerHandle")
  if timer_handle ~= nil then
    local ksl = UEBridge.GetKismetSystemLibrary()
    if UEBridge.IsValidObject(ksl) then
      UEBridge.SafeInvoke(ksl, "K2_ClearAndInvalidateTimerHandle", gs, timer_handle)
    end
  end
end

local function enter_game_flow_state(gs, target_state_obj, context_label)
  if not UEBridge.IsValidObject(gs) or not UEBridge.IsValidObject(target_state_obj) then
    return false
  end
  local flow_svc = UEBridge.SafeGetProperty(gs, "GameFlowService")
  local transitioned = false
  if UEBridge.IsValidObject(flow_svc) then
    transitioned = UEBridge.SafeInvoke(flow_svc, "Ps_EnterGameFlowState", target_state_obj) == true
  end
  if not transitioned then
    transitioned = UEBridge.SafeInvoke(gs, "Ps_EnterGameFlowState", target_state_obj) == true
  end
  if not transitioned then
    ModLog.Once(
      "shf_flow_warn:" .. tostring(context_label),
      "WARN",
      string.format("ShiftFixes could not invoke Ps_EnterGameFlowState (%s); inspect [Probe] output.", tostring(context_label))
    )
  end
  return transitioned
end

local function evaluate_resume_fix(gs, is_overtime_reminder)
  if not mod_cfg or not mod_cfg.ShiftResumeFix.Enabled or not UEBridge.IsValidObject(gs) then
    return
  end
  local allowed = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  local is_host = (allowed == true)
  if not allowed then
    return
  end

  local was_resumed = UEBridge.SafeGetProperty(gs, "bWasActiveShiftResumed") == true
  if not was_resumed then
    local active_data, ok_ad = UEBridge.SafeGetProperty(gs, "ActiveShiftData")
    if ok_ad and active_data ~= nil then
      local ok_r, res_flag = pcall(function()
        return active_data.bWasActiveShiftResumed
      end)
      if ok_r and res_flag == true then
        was_resumed = true
      end
    end
  end

  local elapsed = UEBridge.now_sec() - level_loaded_at
  local flow_state = detect_flow_state_name(gs)

  local decision = PatrolRules.evaluate_resumed_shift({
    is_host = is_host,
    was_active_shift_resumed = was_resumed,
    flow_state = flow_state,
    elapsed_since_load_sec = elapsed,
    is_overtime_reminder = is_overtime_reminder == true,
  }, mod_cfg.ShiftResumeFix)

  if decision.action == "none" then
    return
  end

  if decision.suppress_reminder then
    clear_stale_overtime_timer(gs)
  end

  if decision.action == "transition_to_shift_selection" then
    local sel_obj = UEBridge.SafeGetProperty(gs, "ShiftSelectionStateObj")
    local transitioned = enter_game_flow_state(gs, sel_obj, "resume_shift_selection")
    ModLog.Once(
      "shf01_action:" .. tostring(level_loaded_at),
      "INFO",
      string.format(
        "ShiftResumeFix detected stale resumed state (%s, elapsed=%.1fs); transition=%s, suppressReminder=%s.",
        flow_state,
        elapsed,
        tostring(transitioned),
        tostring(decision.suppress_reminder)
      )
    )
  else
    ModLog.Once(
      "shf01_suppress:" .. tostring(level_loaded_at),
      "INFO",
      string.format("ShiftResumeFix suppressed stale shift-over reminder (reason=%s).", tostring(decision.reason))
    )
  end
end

local function clear_stuck_terminal_state()
  if UEBridge.IsValidObject(cached_shift_end_ability) then
    UEBridge.SafeInvoke(cached_shift_end_ability, "K2_CancelAbility")
    UEBridge.SafeInvoke(cached_shift_end_ability, "K2_EndAbility")
    cached_shift_end_ability = nil
  end
  local pc = UEBridge.GetLocalPlayerController()
  if UEBridge.IsValidObject(pc) then
    UEBridge.SafeInvoke(pc, "SetIgnoreLookInput", false)
  end
  shift_end_state.terminal_tag_cleared_count = shift_end_state.terminal_tag_cleared_count + 1
  ModLog.Info("ShiftEndFix cleared stuck precinct terminal interaction state.")
end

-- Detects orphaned GA_SitDownToWriteShiftEndReport lingering when player interacts with terminal again.
local function on_terminal_can_interact(self_ctx)
  if not mod_cfg or not mod_cfg.ShiftEndFix.Enabled or not mod_cfg.ShiftEndFix.AutoClearStuckTerminalTag then
    return
  end
  local terminal_ab = self_ctx:get()
  if not UEBridge.IsValidObject(terminal_ab) then
    return
  end
  if not UEBridge.IsValidObject(cached_shift_end_ability) then
    return
  end

  local ok_active, is_active = UEBridge.SafeInvoke(cached_shift_end_ability, "IsActive")
  local ended_shift = UEBridge.SafeGetProperty(cached_shift_end_ability, "EndedShift")
  local terminal_ref = UEBridge.SafeGetProperty(cached_shift_end_ability, "PrecinctTerminal")
  local orphan_detected = (ok_active and is_active == false)
    or (ended_shift == true)
    or (not UEBridge.IsValidObject(terminal_ref))

  if orphan_detected then
    local decision = PatrolRules.evaluate_shift_end_request(shift_end_state, {
      trigger = "stuck_terminal_interaction",
      has_stuck_terminal_tag = true,
    }, UEBridge.now_sec(), mod_cfg.ShiftEndFix)
    if decision.allowed and decision.clear_terminal_tag then
      clear_stuck_terminal_state()
    end
  end
end

local function resolve_writing_reports_app(explicit_widget)
  if UEBridge.IsLiveRuntimeObject(explicit_widget) then
    cached_writing_reports_app = explicit_widget
    return explicit_widget
  end
  if UEBridge.IsLiveRuntimeObject(cached_writing_reports_app) then
    return cached_writing_reports_app
  end
  local found = UEBridge.FindLiveWidget("WBP_WritingReports_App_C", nil, nil, WRITING_REPORTS_CLASS_PATH)
  if UEBridge.IsLiveRuntimeObject(found) then
    cached_writing_reports_app = found
    return found
  end
  return nil
end

local function resolve_shift_end_report(explicit_widget)
  if UEBridge.IsLiveRuntimeObject(explicit_widget) then
    cached_shift_end_report = explicit_widget
    return explicit_widget
  end
  if UEBridge.IsLiveRuntimeObject(cached_shift_end_report) then
    return cached_shift_end_report
  end
  local found = UEBridge.FindLiveWidget("WBP_ShiftEndReport_C", "WBP_WritingReports_App_C", "WBP_ShiftEndReport", SHIFT_END_REPORT_CLASS_PATH)
  if UEBridge.IsLiveRuntimeObject(found) then
    cached_shift_end_report = found
    return found
  end
  return nil
end

-- SHF-08 / SHF-08b: Resynchronize WBP_ShiftEndReport_C when Coop replication arrives after widget open
-- (fixes empty summary / 0 SP / 0 CP / 0 XP debrief screen) and force list/score reveal + Leave button.
local function resolve_shift_end_report_view_data(pc, ps)
  local sources = {}
  local gs = UEBridge.GetGameState()
  if UEBridge.IsValidObject(gs) then
    sources[#sources + 1] = gs
  end
  local shift_comp = UEBridge.FindFirstCached("ShiftSystemComponent")
  if UEBridge.IsValidObject(shift_comp) then
    sources[#sources + 1] = shift_comp
  end
  for i = 1, #sources do
    local src = sources[i]
    if UEBridge.IsValidObject(ps) then
      local ok_v, vd = UEBridge.SafeInvoke(src, "GetShiftEndReportViewData", ps)
      if ok_v and vd ~= nil then
        return vd
      end
    end
    if UEBridge.IsValidObject(pc) then
      local ok_v2, vd2 = UEBridge.SafeInvoke(src, "GetShiftEndReportViewData", pc)
      if ok_v2 and vd2 ~= nil then
        return vd2
      end
    end
    local ok_v3, vd3 = UEBridge.SafeInvoke(src, "GetShiftEndReportViewData")
    if ok_v3 and vd3 ~= nil then
      return vd3
    end
  end
  return nil
end

local function resync_shift_end_report_view(report_widget, app_widget)
  if not mod_cfg or not mod_cfg.ShiftEndFix.Enabled then
    return
  end
  local report = resolve_shift_end_report(report_widget)
  local app = resolve_writing_reports_app(app_widget)

  if UEBridge.IsLiveRuntimeObject(report) then
    local pc = UEBridge.GetLocalPlayerController()
    local ps = UEBridge.IsValidObject(pc) and UEBridge.SafeGetProperty(pc, "PlayerState") or nil
    local view_data = resolve_shift_end_report_view_data(pc, ps)
    if view_data ~= nil then
      if UEBridge.SafeInvoke(report, "SetViewData", view_data) then
        -- Ensure encounter summary rows and final score counters visibly reveal instead of staying blank at 0.
        UEBridge.SafeInvoke(report, "PlaySetEntered")
        UEBridge.SafeInvoke(report, "SetEncounterListEntered")
        UEBridge.SafeInvoke(report, "PlayScoreEntered")
        ModLog.Once("shf08_report_resync", "INFO", "ShiftEndFix resynchronized WBP_ShiftEndReport_C view data and revealed summary/scores.")
      end
    end
  end

  if UEBridge.IsLiveRuntimeObject(app) then
    UEBridge.SafeInvoke(app, "EnableLeaveButton")
  end
end

local function invoke_player_state_request_end_shift(gs)
  local invoked = false
  local pc = UEBridge.GetLocalPlayerController()
  if UEBridge.IsValidObject(pc) then
    local ps = UEBridge.SafeGetProperty(pc, "PlayerState")
    if UEBridge.IsValidObject(ps) then
      invoked = UEBridge.SafeInvoke(ps, "Server_RequestToEndShift") == true or invoked
    end
  end
  -- Only the server authority may broadcast Server_RequestToEndShift across other players in PlayerArray;
  -- Coop Guests only submit their own local PlayerState request.
  if UEBridge.IsValidObject(gs) and UEBridge.HasServerAuthority() then
    local pa, ok_pa = UEBridge.SafeGetProperty(gs, "PlayerArray")
    if ok_pa and pa ~= nil then
      pcall(function()
        local n = (pa.GetArrayNum ~= nil) and pa:GetArrayNum() or #pa
        if type(n) == "number" then
          for i = 1, math.min(n, 4) do
            local ps = pa[i]
            if UEBridge.IsValidObject(ps) then
              if UEBridge.SafeInvoke(ps, "Server_RequestToEndShift") == true then
                invoked = true
              end
            end
          end
        end
      end)
    end
  end
  return invoked
end

function ShiftFixes.trigger_force_end_shift()
  if not mod_cfg or not mod_cfg.ShiftEndFix.Enabled then
    return
  end
  local gs = UEBridge.GetGameState()
  local allowed, role = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  local is_host = (allowed == true)
  local flow_state = detect_flow_state_name(gs)
  local is_return = (flow_state == "ReturnToPrecinct")
  local is_debrief = (flow_state == "Debrief")
  local is_late = UEBridge.IsValidObject(gs) and (UEBridge.SafeGetProperty(gs, "bEndingShiftLate") == true) or false
  local is_open_patrol = detect_is_open_patrol(gs)
  local has_stuck_terminal = UEBridge.IsValidObject(cached_shift_end_ability)

  -- If stuck inside the Debrief / Shift End Report screen (WBP_WritingReports_App_C),
  -- unlock Leave and advance cleanly to Shift Selection via the native RPC + UI flow.
  local app = resolve_writing_reports_app(nil)
  if is_debrief or (UEBridge.IsLiveRuntimeObject(app) and UEBridge.SafeGetProperty(app, "bIsWidgetActive") == true) then
    local pc = UEBridge.GetLocalPlayerController()
    if UEBridge.IsLiveRuntimeObject(app) then
      UEBridge.SafeInvoke(app, "EnableLeaveButton")
      UEBridge.SafeInvoke(app, "ContinueToShiftSelection")
    end
    if UEBridge.IsValidObject(pc) then
      UEBridge.SafeInvoke(pc, "Server_NotifyPlayerClosedShiftEndReport")
    end
    ModLog.Info("ShiftEndFix unlocked stuck Debrief/ShiftEndReport screen (EnableLeaveButton + ContinueToShiftSelection).")
    return
  end

  -- Guard ordinary Pause -> Unstuck mid-patrol: never end an active shift unless shift-end is stuck/due.
  if not is_return and not is_late and not has_stuck_terminal then
    ModLog.Debug("ShiftEndFix skipped on Pause->Unstuck: shift is still active without stuck terminal state.")
    return
  end

  local decision = PatrolRules.evaluate_shift_end_request(shift_end_state, {
    trigger = "manual_hotkey",
    is_host = is_host,
    is_open_patrol = is_open_patrol,
    shift_timer_expired = is_late or is_return,
    in_return_to_precinct = is_return,
    has_stuck_terminal_tag = UEBridge.IsValidObject(cached_shift_end_ability),
  }, UEBridge.now_sec(), mod_cfg.ShiftEndFix)

  if not decision.allowed then
    if decision.clear_terminal_tag and decision.action == "clear_stuck_terminal_tag" then
      clear_stuck_terminal_state()
    end
    ModLog.Info(string.format(
      "ShiftEndFix manual request declined (reason=%s, role=%s, openPatrol=%s).",
      tostring(decision.reason),
      role,
      tostring(is_open_patrol)
    ))
    return
  end

  if decision.action == "clear_stuck_terminal_tag" then
    clear_stuck_terminal_state()
    return
  end

  -- Invoke Server_RequestToEndShift on PsPlayerState FIRST (verified real owner in Boston exe),
  -- then ability / HandleShiftEnded / Ps_EnterGameFlowState fallbacks.
  if decision.action == "request_clean_shift_end" then
    local invoked = invoke_player_state_request_end_shift(gs)
    if not invoked and UEBridge.IsValidObject(cached_shift_end_ability) then
      invoked = UEBridge.SafeInvoke(cached_shift_end_ability, "Server_RequestToEndShift") == true
    end
    if not invoked then
      local sit_ab = UEBridge.FindFirstCached("GA_SitDownToWriteShiftEndReport_C")
      if UEBridge.IsValidObject(sit_ab) then
        invoked = UEBridge.SafeInvoke(sit_ab, "Server_RequestToEndShift") == true
      end
    end
    if not invoked and UEBridge.IsValidObject(gs) then
      invoked = UEBridge.SafeInvoke(gs, "HandleShiftEnded") == true
    end
    if not invoked and UEBridge.IsValidObject(gs) then
      local debrief_obj = UEBridge.SafeGetProperty(gs, "DebriefStateObj")
      if UEBridge.IsValidObject(debrief_obj) then
        invoked = enter_game_flow_state(gs, debrief_obj, "force_end_debrief")
      end
    end
    if not invoked then
      ModLog.Once("shf02_end_warn", "WARN", "ShiftEndFix could not invoke Server_RequestToEndShift/HandleShiftEnded/Ps_EnterGameFlowState.")
      if decision.clear_terminal_tag then
        clear_stuck_terminal_state()
      end
    end
    PatrolRules.mark_shift_end_requested(shift_end_state, UEBridge.now_sec())
    ModLog.Info(string.format(
      "ShiftEndFix triggered clean shift end (reason=%s, openPatrol=%s, invoked=%s).",
      tostring(decision.reason),
      tostring(is_open_patrol),
      tostring(invoked)
    ))
  end
end

function ShiftFixes.init(cfg)
  mod_cfg = cfg
  level_loaded_at = UEBridge.now_sec()
  shift_end_state = PatrolRules.create_shift_end_state()
  cached_shift_end_ability = nil
  cached_writing_reports_app = nil
  cached_shift_end_report = nil
  last_precinct = nil

  UEBridge.SafeRegisterHook("SHF01.ClientRestart", CLIENT_RESTART_HOOKS, function()
    level_loaded_at = UEBridge.now_sec()
    cached_shift_end_ability = nil
    last_precinct = nil
  end)

  if cfg.ShiftResumeFix.Enabled then
    UEBridge.SafeRegisterHook("SHF01.GameFlowChanged", GAMESTATE_FLOW_HOOKS, function(self_ctx)
      evaluate_resume_fix(self_ctx:get(), false)
    end)
    UEBridge.SafeRegisterHook("SHF01.ShiftStarted", GAMESTATE_SHIFT_STARTED_HOOKS, function(self_ctx)
      local gs = self_ctx:get()
      evaluate_resume_fix(gs, false)
      schedule_patrol_car_check(gs)
    end)
    UEBridge.SafeRegisterHook("SHF01.ShiftDutyEnded", GAMESTATE_SHIFT_ENDED_HOOKS, function(self_ctx)
      evaluate_resume_fix(self_ctx:get(), false)
    end)
    -- Distinct hook_ids for the two overtime reminder UFunctions.
    UEBridge.SafeRegisterHook("SHF01.OvertimeTick", GAMESTATE_OVERTIME_TICK_HOOKS, function(self_ctx)
      evaluate_resume_fix(self_ctx:get(), true)
    end)
    UEBridge.SafeRegisterHook("SHF01.ShiftOverFeedback", GAMESTATE_SHIFTOVER_FEEDBACK_HOOKS, function(self_ctx)
      evaluate_resume_fix(self_ctx:get(), true)
    end)
  else
    ModLog.Debug("ShiftResumeFix disabled in config.ini.")
    if cfg.ShiftQoL.Enabled and cfg.ShiftQoL.RecoverMissingPatrolCar then
      UEBridge.SafeRegisterHook("SHF06.ShiftStarted", GAMESTATE_SHIFT_STARTED_HOOKS, function(self_ctx)
        schedule_patrol_car_check(self_ctx:get())
      end)
    end
  end

  if cfg.ShiftQoL.Enabled then
    if cfg.ShiftQoL.FixDurationSelector then
      UEBridge.SafeRegisterHook("SHF03.DurationSelector", SHIFT_DURATION_SELECTOR_HOOKS, nil, on_shift_duration_selector_post)
    end
    if cfg.ShiftQoL.RecoverMissingPatrolCar then
      UEBridge.SafeNotifyOnNewObject(PRECINCT_CLASS_PATH, function(obj)
        if UEBridge.IsValidObject(obj) then
          local full = UEBridge.GetFullNameSafe(obj)
          if not full:find("Default__", 1, true) then
            last_precinct = obj
          end
        end
      end)
    end
  else
    ModLog.Debug("ShiftQoL disabled in config.ini.")
  end

  if cfg.ShiftEndFix.Enabled then
    UEBridge.SafeRegisterHook("SHF02.SitDownActivate", SITDOWN_ACTIVATE_HOOKS, function(self_ctx)
      cached_shift_end_ability = self_ctx:get()
      ModLog.Debug("GA_SitDownToWriteShiftEndReport activated.")
    end)
    UEBridge.SafeRegisterHook("SHF02.RequestEndShift", SITDOWN_REQUEST_END_HOOKS, function(self_ctx)
      cached_shift_end_ability = self_ctx:get()
      ModLog.Info("GA_SitDownToWriteShiftEndReport:Server_RequestToEndShift observed.")
    end)
    UEBridge.SafeRegisterHook("SHF02.TerminalCanInteract", TERMINAL_CAN_INTERACT_HOOKS, on_terminal_can_interact)
    UEBridge.SafeRegisterHook("SHF08.WritingReportsActivate", WRITING_REPORTS_ACTIVATE_HOOKS, nil, function(self_ctx)
      local w = self_ctx and self_ctx:get() or nil
      if UEBridge.IsLiveRuntimeObject(w) then
        cached_writing_reports_app = w
        for _, delay_ms in ipairs({ 700, 1800, 3500 }) do
          UEBridge.SafeExecuteWithDelay(math.floor(delay_ms), function()
            resync_shift_end_report_view(nil, w)
          end)
        end
      end
    end)
    UEBridge.SafeRegisterHook("SHF08.ShiftEndReportActivate", SHIFT_END_REPORT_ACTIVATE_HOOKS, nil, function(self_ctx)
      local w = self_ctx and self_ctx:get() or nil
      if UEBridge.IsLiveRuntimeObject(w) then
        cached_shift_end_report = w
        for _, delay_ms in ipairs({ 700, 1800, 3500 }) do
          UEBridge.SafeExecuteWithDelay(math.floor(delay_ms), function()
            resync_shift_end_report_view(w, nil)
          end)
        end
      end
    end)
    UEBridge.SafeRegisterHook("SHF08b.ClientReceivedShiftReport", CLIENT_RECEIVED_SHIFT_REPORT_HOOKS, nil, function()
      UEBridge.SafeExecuteWithDelay(math.floor(300), function()
        resync_shift_end_report_view(nil, nil)
      end)
      UEBridge.SafeExecuteWithDelay(math.floor(1200), function()
        resync_shift_end_report_view(nil, nil)
      end)
    end)
    UEBridge.SafeRegisterHook("SHF02.WaitingForPlayers", WAITING_END_SHIFT_HOOKS, function(self_ctx)
      local widget = self_ctx:get()
      if UEBridge.IsValidObject(widget) then
        local ok_all, all_want = UEBridge.SafeInvoke(widget, "DoAllPlayersWantToEndTheShift")
        ModLog.Debug("WBP_WaitingForPlayerToEndShift updated (allPlayersWantEnd=" .. tostring(ok_all and all_want) .. ").")
      end
    end)

    UEBridge.RegisterNativeUnstuckHandler("ShiftEndFix.Recover", ShiftFixes.trigger_force_end_shift)
  else
    ModLog.Debug("ShiftEndFix disabled in config.ini.")
  end
end

return ShiftFixes
