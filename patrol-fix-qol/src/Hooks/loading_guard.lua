-- SHF-07 / MP-05: Infinite Loading Screen & Coop Wait Unblocker (ClientSafe).
-- Recovers stuck LoadingScreenSubsystem locks, hung Coop WaitForClientLoadingToHideLoadingScreen,
-- stuck WBP_AsyncWaitPopup (DIM_UIOnly), and fullscreen WBP_LoadingSpinner overlays.
-- Hardened v0.4.4:
--   * Never hides the mouse cursor or forces EnableInput unless a loading overlay/lock was actually
--     dismissed AND UEBridge.CanTouchInputMode() confirms no menu/map/popup is open.
--   * Logs exact trigger flags + SafeInvoke failure reasons (visible even with FullLogging = false).
--   * Keeps trigger flags alive across bounded retries (MaxAutoRetries) instead of clearing after a no-op.
-- Zero FindAllOf scans, zero ReceiveTick hooks.
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local LoadingScreenGuard = {}

local mod_cfg = nil
local state = PatrolRules.create_loading_guard_state()
local cached_async_wait_popup = nil
local cached_loading_spinner = nil
local async_wait_active = false
local spinner_active = false
local coop_client_wait_active = false

local ASYNC_WAIT_POPUP_CLASS = "/Game/Core/Application/GUI/MultiplayerOverview/WBP_AsyncWaitPopup.WBP_AsyncWaitPopup_C"
local LOADING_SPINNER_CLASS = "/Game/Core/Application/GUI/WBP_LoadingSpinner.WBP_LoadingSpinner_C"

local ASYNC_WAIT_OPEN_HOOKS = {
  "/Game/Core/Application/GUI/MultiplayerOverview/WBP_AsyncWaitPopup.WBP_AsyncWaitPopup_C:HandleAsyncWaitPopupRequest",
  "Function /Game/Core/Application/GUI/MultiplayerOverview/WBP_AsyncWaitPopup.WBP_AsyncWaitPopup_C:HandleAsyncWaitPopupRequest",
}

local ASYNC_WAIT_COMPLETE_HOOKS = {
  "/Game/Core/Application/GUI/MultiplayerOverview/WBP_AsyncWaitPopup.WBP_AsyncWaitPopup_C:HandleAsyncWaitPopupRequestComplete",
  "Function /Game/Core/Application/GUI/MultiplayerOverview/WBP_AsyncWaitPopup.WBP_AsyncWaitPopup_C:HandleAsyncWaitPopupRequestComplete",
}

local ASYNC_WAIT_DEACTIVATE_HOOKS = {
  "/Game/Core/Application/GUI/MultiplayerOverview/WBP_AsyncWaitPopup.WBP_AsyncWaitPopup_C:HandleDeactivateWidget",
  "Function /Game/Core/Application/GUI/MultiplayerOverview/WBP_AsyncWaitPopup.WBP_AsyncWaitPopup_C:HandleDeactivateWidget",
}

local SPINNER_SHOW_HOOKS = {
  "/Game/Core/Application/GUI/WBP_LoadingSpinner.WBP_LoadingSpinner_C:Show",
  "Function /Game/Core/Application/GUI/WBP_LoadingSpinner.WBP_LoadingSpinner_C:Show",
}

local SPINNER_HIDE_HOOKS = {
  "/Game/Core/Application/GUI/WBP_LoadingSpinner.WBP_LoadingSpinner_C:Hide",
  "Function /Game/Core/Application/GUI/WBP_LoadingSpinner.WBP_LoadingSpinner_C:Hide",
}

local COOP_CLIENT_WAIT_HOOKS = {
  "/Script/Boston.PsSessionSubsystem:WaitForClientLoadingToHideLoadingScreen",
  "Function /Script/Boston.PsSessionSubsystem:WaitForClientLoadingToHideLoadingScreen",
}

local CLIENT_RESTART_HOOKS = {
  "/Script/Engine.PlayerController:ClientRestart",
}

local function is_world_busy_streaming()
  local pc = UEBridge.GetLocalPlayerController()
  if not UEBridge.IsValidObject(pc) then
    return false
  end
  local ok_w, world = UEBridge.SafeInvoke(pc, "GetWorld")
  if not ok_w or not UEBridge.IsValidObject(world) then
    return false
  end
  local num_loading, ok_num = UEBridge.SafeGetProperty(world, "NumStreamingLevelsBeingLoaded")
  if ok_num and type(num_loading) == "number" and num_loading > 0 then
    return true
  end
  return false
end

local function is_loading_screen_currently_shown()
  local lss = UEBridge.FindFirstCached("LoadingScreenSubsystem")
  if not UEBridge.IsValidObject(lss) then
    return false, nil
  end
  local ok_s, shown = UEBridge.SafeInvoke(lss, "IsLoadingScreenShown")
  if ok_s and shown == true then
    return true, lss
  end
  return false, lss
end

local function log_invoke_failure(tag, method_name, err_msg)
  ModLog.Once(
    "lsg_fail:" .. tostring(tag),
    "WARN",
    string.format("LoadingScreenGuard %s failed: %s", tostring(method_name), tostring(err_msg or "returned_false"))
  )
end

local function try_dismiss_lss(lss, pc, mc, actions)
  local dismissed = false
  if not UEBridge.IsValidObject(lss) then
    return false
  end

  local _, ls_enabled = UEBridge.SafeInvoke(lss, "AreLoadingScreensEnabled")
  local _, mp_enabled = UEBridge.SafeInvoke(lss, "IsMoviePlayerEnabled")
  ModLog.Once(
    "lsg_diag_state",
    "INFO",
    string.format(
      "LoadingScreenGuard LoadingScreenSubsystem state: AreLoadingScreensEnabled=%s, IsMoviePlayerEnabled=%s.",
      tostring(ls_enabled),
      tostring(mp_enabled)
    )
  )

  local ok_unlock, _, err_unlock = UEBridge.SafeInvoke(lss, "HandleShowLoadingScreenLockUnlocked")
  if ok_unlock then
    actions[#actions + 1] = "UnlockLoadingScreenLock"
    dismissed = true
  else
    log_invoke_failure("unlock", "HandleShowLoadingScreenLockUnlocked", err_unlock)
  end

  -- Try RequestHideLoadingScreenFor with valid owning objects (verified in AesirLoadingScreen RTTI).
  for _, req_spec in ipairs({
    { label = "pc", obj = pc },
    { label = "mc", obj = mc },
    { label = "lss", obj = lss },
  }) do
    if UEBridge.IsValidObject(req_spec.obj) then
      local ok_rh, _, err_rh = UEBridge.SafeInvoke(lss, "RequestHideLoadingScreenFor", req_spec.obj)
      if ok_rh then
        actions[#actions + 1] = "RequestHideLoadingScreenFor(" .. req_spec.label .. ")"
        dismissed = true
        break
      else
        log_invoke_failure("req_hide_" .. req_spec.label, "RequestHideLoadingScreenFor", err_rh)
      end
    end
  end

  local ok_dis, _, err_dis = UEBridge.SafeInvoke(lss, "SetLoadingScreensEnabled", false)
  if ok_dis then
    actions[#actions + 1] = "DisableLoadingScreen"
    dismissed = true
    local captured_lss = lss
    UEBridge.SafeExecuteWithDelay(math.floor(1500), function()
      if UEBridge.IsValidObject(captured_lss) then
        UEBridge.SafeInvoke(captured_lss, "SetLoadingScreensEnabled", true)
      end
    end)
  else
    log_invoke_failure("disable", "SetLoadingScreensEnabled", err_dis)
  end

  return dismissed
end

local function apply_loading_recovery(decision, trigger_labels)
  local allowed, role, deny_reason = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    ModLog.Once("lsg_denied:" .. tostring(deny_reason), "DEBUG", "LoadingScreenGuard skipped (" .. tostring(deny_reason) .. ", role=" .. role .. ").")
    return
  end

  local actions = {}
  local dismissed_any = false
  local pc = UEBridge.GetLocalPlayerController()
  local mc = UEBridge.IsValidObject(pc) and UEBridge.GetMenuController(pc) or nil

  if decision.dismiss_loading_screen then
    local lss = UEBridge.FindFirstCached("LoadingScreenSubsystem")
    if try_dismiss_lss(lss, pc, mc, actions) then
      dismissed_any = true
    end

    if UEBridge.IsValidObject(mc) and mod_cfg.LoadingScreenGuard.UnblockCoopClientWait then
      local ok_hc, _, err_hc = UEBridge.SafeInvoke(mc, "HandleOnLoadingScreenHideForClient")
      if ok_hc then
        actions[#actions + 1] = "HandleOnLoadingScreenHideForClient"
        dismissed_any = true
      else
        log_invoke_failure("mc_hide", "HandleOnLoadingScreenHideForClient", err_hc)
        local ok_on, _, err_on = UEBridge.SafeInvoke(mc, "OnLoadingScreenHideForClient")
        if ok_on then
          actions[#actions + 1] = "OnLoadingScreenHideForClient"
          dismissed_any = true
        else
          log_invoke_failure("mc_on_hide", "OnLoadingScreenHideForClient", err_on)
        end
      end
    end
  end

  if decision.dismiss_async_wait then
    local popup = UEBridge.IsLiveRuntimeObject(cached_async_wait_popup) and cached_async_wait_popup or UEBridge.FindFirstCached("WBP_AsyncWaitPopup_C")
    if UEBridge.IsLiveRuntimeObject(popup) then
      local active_val, ok_a = UEBridge.SafeGetProperty(popup, "bIsWidgetActive")
      if (ok_a and active_val == true) or async_wait_active then
        if UEBridge.SafeInvoke(popup, "HandleAsyncWaitPopupRequestComplete") then
          actions[#actions + 1] = "CompleteAsyncWaitPopup"
          dismissed_any = true
        end
        if UEBridge.SafeInvoke(popup, "DeactivateWidget") then
          actions[#actions + 1] = "DeactivateAsyncWaitPopup"
          dismissed_any = true
        end
      end
    end
    local spinner = UEBridge.IsLiveRuntimeObject(cached_loading_spinner) and cached_loading_spinner or UEBridge.FindFirstCached("WBP_LoadingSpinner_C")
    if UEBridge.IsLiveRuntimeObject(spinner) and (spinner_active or decision.reason == "manual_loading_escape") then
      if UEBridge.SafeInvoke(spinner, "Hide") then
        actions[#actions + 1] = "HideLoadingSpinner"
        dismissed_any = true
      end
    end
  end

  if UEBridge.IsValidObject(pc) then
    if decision.flush_level_streaming and (dismissed_any or decision.reason == "manual_loading_escape") then
      local ok_fl, _, err_fl = UEBridge.SafeInvoke(pc, "ClientFlushLevelStreaming")
      if ok_fl then
        actions[#actions + 1] = "ClientFlushLevelStreaming"
      else
        log_invoke_failure("flush", "ClientFlushLevelStreaming", err_fl)
      end
    end

    -- Never hide the mouse cursor over an open menu/map or when no loading overlay was actually dismissed.
    if decision.restore_input or (decision.restore_input_if_dismissed and dismissed_any) then
      local can_touch, input_reason = UEBridge.CanTouchInputMode(false, pc)
      if can_touch then
        UEBridge.SafeSetProperty(pc, "bShowMouseCursor", false)
        if UEBridge.SafeInvoke(pc, "EnableInput", pc) then
          actions[#actions + 1] = "EnableInput"
        end
      else
        ModLog.Debug("LoadingScreenGuard skipped cursor/input reset (" .. tostring(input_reason) .. ").")
      end
    end
  end

  local still_shown = is_loading_screen_currently_shown()
  local succeeded = dismissed_any and (not still_shown)
  if succeeded then
    async_wait_active = false
    spinner_active = false
    coop_client_wait_active = false
  end
  PatrolRules.mark_loading_recovered(state, UEBridge.now_sec(), succeeded)

  ModLog.Info(string.format(
    "LoadingScreenGuard %s (reason=%s, triggers=%s, actions=%s, stillShown=%s, attempt=%d, total=%d).",
    succeeded and "recovered stuck loading state" or "attempt did not clear loading screen",
    tostring(decision.reason),
    (trigger_labels and #trigger_labels > 0) and table.concat(trigger_labels, "+") or "manual",
    (#actions > 0) and table.concat(actions, ",") or "none",
    tostring(still_shown),
    tonumber(state.attempt_count_current) or 0,
    tonumber(state.recovery_count) or 0
  ))
end

local function collect_trigger_labels(shown, popup_stuck)
  local labels = {}
  if shown then
    labels[#labels + 1] = "lss_shown"
  end
  if popup_stuck then
    labels[#labels + 1] = "async_wait"
  end
  if spinner_active then
    labels[#labels + 1] = "spinner"
  end
  if coop_client_wait_active then
    labels[#labels + 1] = "coop_client_wait"
  end
  return labels
end

local function run_watchdog_step()
  if not mod_cfg or not mod_cfg.LoadingScreenGuard.Enabled or not mod_cfg.LoadingScreenGuard.AutoRecoverInfiniteLoading then
    return
  end
  local shown = is_loading_screen_currently_shown()
  local popup_stuck = async_wait_active
  if not popup_stuck and UEBridge.IsLiveRuntimeObject(cached_async_wait_popup) then
    local val, ok = UEBridge.SafeGetProperty(cached_async_wait_popup, "bIsWidgetActive")
    if ok and val == true then
      popup_stuck = true
    end
  end
  if not shown and not popup_stuck and not spinner_active and not coop_client_wait_active then
    if state.loading_active then
      PatrolRules.on_loading_ended(state)
    end
    return
  end

  local trigger_labels = collect_trigger_labels(shown, popup_stuck)
  local decision = PatrolRules.evaluate_infinite_loading(state, {
    loading_screen_shown = shown,
    async_wait_active = popup_stuck,
    spinner_active = spinner_active,
    coop_client_wait = coop_client_wait_active,
    world_streaming_busy = is_world_busy_streaming(),
    kind = trigger_labels[1] or "loading_screen",
  }, UEBridge.now_sec(), mod_cfg.LoadingScreenGuard)

  if decision.should_recover then
    apply_loading_recovery(decision, trigger_labels)
  end
end

function LoadingScreenGuard.trigger_manual_escape()
  if not mod_cfg or not mod_cfg.LoadingScreenGuard.Enabled then
    return
  end
  local shown = is_loading_screen_currently_shown()
  local popup_stuck = async_wait_active
  if not popup_stuck and UEBridge.IsLiveRuntimeObject(cached_async_wait_popup) then
    local val, ok = UEBridge.SafeGetProperty(cached_async_wait_popup, "bIsWidgetActive")
    if ok and val == true then
      popup_stuck = true
    end
  end
  -- Avoid interfering with normal Pause -> Unstuck when no loading screen or wait overlay is active.
  if not shown and not popup_stuck and not spinner_active and not coop_client_wait_active then
    ModLog.Debug("LoadingScreenGuard skipped on Pause->Unstuck: no active loading overlay.")
    return
  end
  local decision = PatrolRules.evaluate_infinite_loading(state, {
    manual_trigger = true,
  }, UEBridge.now_sec(), mod_cfg.LoadingScreenGuard)
  if decision.should_recover then
    apply_loading_recovery(decision, collect_trigger_labels(shown, popup_stuck))
  else
    ModLog.Debug("LoadingScreenGuard manual escape skipped: " .. tostring(decision.reason))
  end
end

local function is_fullscreen_spinner(widget)
  if not UEBridge.IsLiveRuntimeObject(widget) then
    return false
  end
  local name = UEBridge.GetFullNameSafe(widget)
  for _, ignore_tok in ipairs({
    "BackgroundInfo",
    "Computer",
    "App",
    "MapApp",
    "AssignmentPopup",
    "ShiftSelection",
    "DistrictSelection",
    "MultiplayerOverview",
  }) do
    if name:find(ignore_tok, 1, true) ~= nil then
      return false
    end
  end
  return true
end

function LoadingScreenGuard.init(cfg)
  mod_cfg = cfg
  state = PatrolRules.create_loading_guard_state()
  cached_async_wait_popup = nil
  cached_loading_spinner = nil
  async_wait_active = false
  spinner_active = false
  coop_client_wait_active = false

  local sec = cfg.LoadingScreenGuard
  if not sec or not sec.Enabled then
    ModLog.Debug("LoadingScreenGuard disabled in config.ini.")
    return
  end

  UEBridge.SafeNotifyOnNewObject(ASYNC_WAIT_POPUP_CLASS, function(obj)
    cached_async_wait_popup = obj
  end)
  UEBridge.SafeNotifyOnNewObject(LOADING_SPINNER_CLASS, function(obj)
    if is_fullscreen_spinner(obj) then
      cached_loading_spinner = obj
    end
  end)

  UEBridge.SafeRegisterHook("SHF07.AsyncWaitOpen", ASYNC_WAIT_OPEN_HOOKS, function(self_ctx)
    local w = self_ctx and self_ctx:get() or nil
    if UEBridge.IsLiveRuntimeObject(w) then
      cached_async_wait_popup = w
    end
    async_wait_active = true
    PatrolRules.on_loading_started(state, "async_wait_popup", UEBridge.now_sec())
  end)

  UEBridge.SafeRegisterHook("SHF07.AsyncWaitComplete", ASYNC_WAIT_COMPLETE_HOOKS, function()
    async_wait_active = false
  end)

  UEBridge.SafeRegisterHook("SHF07.AsyncWaitDeactivate", ASYNC_WAIT_DEACTIVATE_HOOKS, function()
    async_wait_active = false
  end)

  UEBridge.SafeRegisterHook("SHF07.SpinnerShow", SPINNER_SHOW_HOOKS, function(self_ctx)
    local w = self_ctx and self_ctx:get() or nil
    if not is_fullscreen_spinner(w) then
      return
    end
    cached_loading_spinner = w
    spinner_active = true
    PatrolRules.on_loading_started(state, "loading_spinner", UEBridge.now_sec())
  end)

  UEBridge.SafeRegisterHook("SHF07.SpinnerHide", SPINNER_HIDE_HOOKS, function(self_ctx)
    local w = self_ctx and self_ctx:get() or nil
    if w == nil or is_fullscreen_spinner(w) then
      spinner_active = false
    end
  end)

  if sec.UnblockCoopClientWait then
    UEBridge.SafeRegisterHook("MP05.CoopClientLoadingWait", COOP_CLIENT_WAIT_HOOKS, function()
      coop_client_wait_active = true
      PatrolRules.on_loading_started(state, "coop_client_wait", UEBridge.now_sec())
    end)
  end

  UEBridge.SafeRegisterHook("SHF07.ClientRestart", CLIENT_RESTART_HOOKS, function()
    coop_client_wait_active = false
    async_wait_active = false
    spinner_active = false
    PatrolRules.on_loading_ended(state)
  end)

  UEBridge.RegisterNativeUnstuckHandler("LoadingScreenGuard.Escape", LoadingScreenGuard.trigger_manual_escape)

  UEBridge.StartLoop("LoadingScreenGuard.Watchdog", math.floor(3000), run_watchdog_step)
end

return LoadingScreenGuard
