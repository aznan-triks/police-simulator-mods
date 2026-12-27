-- QOL-10: In-Game Loaded Indicator (ClientSafe).
-- Confirms visually that PatrolFixAndQoL is loaded and running:
--   1. Main Menu version stamp on WBP_ProjectVersionText_C (TextBlock).
--   2. Non-blocking HUD corner badge on WBP_AppDevInfo_C (BetaLabelRoot / BetaLabelText,
--      ESlateVisibility::HitTestInvisible = 3; DevBuildInfo remains Collapsed = 1).
-- Zero FindAllOf scans, zero ReceiveTick hooks; refreshes lazily via UEBridge's single GameThread scheduler.
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local StatusIndicator = {}

local mod_cfg = nil
local mod_name = "PatrolFixAndQoL"
local mod_version = "0.4.6"
local active_module_count = 0
local state = PatrolRules.create_loaded_indicator_state()

local cached_dev_info = nil
local cached_version_widget = nil

-- UE4 ESlateVisibility enum values
local VISIBILITY_COLLAPSED = 1
local VISIBILITY_HIT_TEST_INVISIBLE = 3

local APP_DEV_INFO_CLASS_PATH = "/Game/Core/Application/GUI/WBP_AppDevInfo.WBP_AppDevInfo_C"
local VERSION_TEXT_CLASS_PATH = "/Game/Core/Application/GUI/MainMenu/Elements/WBP_ProjectVersionText.WBP_ProjectVersionText_C"

local APP_DEV_INFO_INIT_HOOKS = {
  "/Game/Core/Application/GUI/WBP_AppDevInfo.WBP_AppDevInfo_C:OnInitialized",
  "Function /Game/Core/Application/GUI/WBP_AppDevInfo.WBP_AppDevInfo_C:OnInitialized",
}

local APP_DEV_INFO_PRECONSTRUCT_HOOKS = {
  "/Game/Core/Application/GUI/WBP_AppDevInfo.WBP_AppDevInfo_C:PreConstruct",
  "Function /Game/Core/Application/GUI/WBP_AppDevInfo.WBP_AppDevInfo_C:PreConstruct",
}

local VERSION_TEXT_PRECONSTRUCT_HOOKS = {
  "/Game/Core/Application/GUI/MainMenu/Elements/WBP_ProjectVersionText.WBP_ProjectVersionText_C:PreConstruct",
  "Function /Game/Core/Application/GUI/MainMenu/Elements/WBP_ProjectVersionText.WBP_ProjectVersionText_C:PreConstruct",
}

local CLIENT_RESTART_HOOKS = {
  "/Script/Engine.PlayerController:ClientRestart",
}

local function count_enabled_modules(cfg)
  if type(cfg) ~= "table" then
    return 0
  end
  local sections = {
    "OnFootInputFix",
    "VehicleSearch",
    "ShiftResumeFix",
    "ShiftEndFix",
    "ShiftQoL",
    "AccidentFixes",
    "CalloutFilter",
    "PatrolZone",
    "Unstuck",
    "BackupUnstuck",
    "ConductPointsGuard",
    "PrecinctDoorFix",
    "CoopSyncFix",
    "QuickRepairGuard",
    "MovementQoL",
    "SuspectFix",
    "LoadingScreenGuard",
    "DialogueSkipFix",
    "DrivingHudQoL",
    "NpcNotebook",
    "ActionCancel",
  }
  local n = 0
  for _, sec_name in ipairs(sections) do
    local sec = cfg[sec_name]
    if type(sec) == "table" and sec.Enabled == true then
      n = n + 1
    end
  end
  return n
end

local function get_current_world_id()
  local pc = UEBridge.GetLocalPlayerController()
  if not UEBridge.IsValidObject(pc) then
    return ""
  end
  local ok_w, world = UEBridge.SafeInvoke(pc, "GetWorld")
  if ok_w and UEBridge.IsValidObject(world) then
    return UEBridge.GetFullNameSafe(world)
  end
  return ""
end

local function resolve_version_widget()
  if UEBridge.IsLiveRuntimeObject(cached_version_widget) then
    return cached_version_widget
  end
  local found = UEBridge.FindLiveWidget("WBP_ProjectVersionText_C", "WBP_MainLayout_C", "WBP_ProjectVersionText", VERSION_TEXT_CLASS_PATH)
  if UEBridge.IsLiveRuntimeObject(found) then
    cached_version_widget = found
    return found
  end
  return nil
end

local function resolve_dev_info_widget()
  if UEBridge.IsLiveRuntimeObject(cached_dev_info) then
    return cached_dev_info
  end
  local found = UEBridge.FindLiveWidget("WBP_AppDevInfo_C", "WBP_ApplicationHudLayer_C", "WBP_AppDevInfo", APP_DEV_INFO_CLASS_PATH)
  if UEBridge.IsLiveRuntimeObject(found) then
    cached_dev_info = found
    return found
  end
  return nil
end

local function apply_main_menu_version_stamp(widget)
  if not mod_cfg or not mod_cfg.General.ShowLoadedIndicator then
    return false
  end
  local target = UEBridge.IsLiveRuntimeObject(widget) and widget or resolve_version_widget()
  if not UEBridge.IsLiveRuntimeObject(target) then
    return false
  end
  cached_version_widget = target

  local tb = UEBridge.SafeGetProperty(target, "TextBlock")
  if not UEBridge.IsValidObject(tb) then
    return false
  end

  local base_str = ""
  local ok_get, cur_ftext = UEBridge.SafeInvoke(tb, "GetText")
  if ok_get and cur_ftext ~= nil then
    base_str = UEBridge.FTextToString(cur_ftext)
  end

  local stamped = PatrolRules.format_version_stamp(base_str, mod_name, mod_version)
  if stamped == base_str and base_str ~= "" then
    return true
  end

  local ftext = UEBridge.MakeFText(stamped)
  if ftext == nil then
    return false
  end

  local ok_set = UEBridge.SafeInvoke(tb, "SetText", ftext)
  if ok_set then
    ModLog.Once("indicator_menu_ok", "INFO", "StatusIndicator stamped Main Menu version text: " .. stamped)
  end
  return ok_set
end

local function apply_hud_badge(widget, should_show, badge_text)
  local target = UEBridge.IsLiveRuntimeObject(widget) and widget or resolve_dev_info_widget()
  if not UEBridge.IsLiveRuntimeObject(target) then
    return false
  end
  cached_dev_info = target

  local beta_root = UEBridge.SafeGetProperty(target, "BetaLabelRoot")
  local beta_text = UEBridge.SafeGetProperty(target, "BetaLabelText")
  if not UEBridge.IsValidObject(beta_root) or not UEBridge.IsValidObject(beta_text) then
    return false
  end

  -- Keep internal developer build info collapsed so Shipping builds never show debug spam.
  local dev_build_info = UEBridge.SafeGetProperty(target, "DevBuildInfo")
  if UEBridge.IsValidObject(dev_build_info) then
    UEBridge.SafeInvoke(dev_build_info, "SetVisibility", VISIBILITY_COLLAPSED)
  end

  if not should_show then
    if state.is_visible then
      UEBridge.SafeInvoke(beta_root, "SetVisibility", VISIBILITY_COLLAPSED)
      state.is_visible = false
    end
    return true
  end

  -- Fast no-op when badge is already visible with the exact same text and no new widget was passed.
  if widget == nil and state.is_visible and state.last_applied_text == badge_text then
    return true
  end

  local ftext = UEBridge.MakeFText(badge_text)
  if ftext == nil then
    return false
  end

  UEBridge.SafeInvoke(target, "SetVisibility", VISIBILITY_HIT_TEST_INVISIBLE)
  local ok_text = UEBridge.SafeInvoke(beta_text, "SetText", ftext)
  UEBridge.SafeInvoke(beta_text, "SetVisibility", VISIBILITY_HIT_TEST_INVISIBLE)
  local ok_vis = UEBridge.SafeInvoke(beta_root, "SetVisibility", VISIBILITY_HIT_TEST_INVISIBLE)

  if ok_text or ok_vis then
    state.is_visible = true
    state.last_applied_text = badge_text
    ModLog.Once(
      "indicator_hud_ok",
      "INFO",
      string.format("StatusIndicator active (%s): %s", tostring(mod_cfg.General.IndicatorMode), badge_text)
    )
    return true
  end
  return false
end

local function refresh_indicator(force_widget)
  if not mod_cfg or not mod_cfg.General.ShowLoadedIndicator then
    return
  end

  local world_id = get_current_world_id()
  local lower_world = string.lower(world_id or "")
  if UEBridge.IsValidObject(cached_version_widget) or lower_world == "" or lower_world:find("menu", 1, true) ~= nil then
    apply_main_menu_version_stamp(nil)
  end

  local role = UEBridge.GetNetworkAuthority()
  local decision = PatrolRules.evaluate_loaded_indicator(
    state,
    { world_id = world_id },
    UEBridge.now_sec(),
    mod_cfg.General
  )
  local badge_text = PatrolRules.format_loaded_indicator_text(mod_name, mod_version, role, active_module_count)
  apply_hud_badge(force_widget, decision.should_show, badge_text)
end

local function schedule_refresh(delay_ms, widget)
  UEBridge.SafeExecuteWithDelay(math.floor(delay_ms or 250), function()
    refresh_indicator(widget)
  end)
end

function StatusIndicator.init(cfg, _mod_root, name, version)
  mod_cfg = cfg
  mod_name = name or "PatrolFixAndQoL"
  mod_version = version or "0.4.6"
  active_module_count = count_enabled_modules(cfg)
  state = PatrolRules.create_loaded_indicator_state()
  cached_dev_info = nil
  cached_version_widget = nil

  if not cfg or not cfg.General or not cfg.General.ShowLoadedIndicator then
    ModLog.Debug("StatusIndicator disabled in config.ini (ShowLoadedIndicator = false).")
    return
  end

  UEBridge.SafeNotifyOnNewObject(APP_DEV_INFO_CLASS_PATH, function(obj)
    cached_dev_info = obj
    schedule_refresh(250, obj)
  end)

  UEBridge.SafeNotifyOnNewObject(VERSION_TEXT_CLASS_PATH, function(obj)
    cached_version_widget = obj
    UEBridge.SafeExecuteWithDelay(math.floor(150), function()
      apply_main_menu_version_stamp(obj)
    end)
  end)

  UEBridge.SafeRegisterHook("QOL10.AppDevInfoInit", APP_DEV_INFO_INIT_HOOKS, nil, function(self_ctx)
    local widget = self_ctx and self_ctx:get() or nil
    if UEBridge.IsLiveRuntimeObject(widget) then
      cached_dev_info = widget
      schedule_refresh(200, widget)
    end
  end)

  UEBridge.SafeRegisterHook("QOL10.AppDevInfoPreConstruct", APP_DEV_INFO_PRECONSTRUCT_HOOKS, nil, function(self_ctx)
    local widget = self_ctx and self_ctx:get() or nil
    if UEBridge.IsLiveRuntimeObject(widget) then
      cached_dev_info = widget
      schedule_refresh(200, widget)
    end
  end)

  UEBridge.SafeRegisterHook("QOL10.VersionTextPreConstruct", VERSION_TEXT_PRECONSTRUCT_HOOKS, nil, function(self_ctx)
    local widget = self_ctx and self_ctx:get() or nil
    if UEBridge.IsLiveRuntimeObject(widget) then
      cached_version_widget = widget
      UEBridge.SafeExecuteWithDelay(math.floor(100), function()
        apply_main_menu_version_stamp(widget)
      end)
    end
  end)

  UEBridge.SafeRegisterHook("QOL10.ClientRestart", CLIENT_RESTART_HOOKS, function()
    if not UEBridge.IsLiveRuntimeObject(cached_dev_info) then
      cached_dev_info = nil
    end
    if not UEBridge.IsLiveRuntimeObject(cached_version_widget) then
      cached_version_widget = nil
    end
    schedule_refresh(1000, nil)
  end)

  -- Purely event-driven (zero permanent background loop): initial one-shot refresh + optional temporary hide timer.
  schedule_refresh(1500, nil)
  if tostring(cfg.General.IndicatorMode or "permanent") == "temporary" then
    local hide_ms = math.max(1000, math.floor(((cfg.General.IndicatorDurationSec or 8.0) + 0.5) * 1000))
    schedule_refresh(hide_ms, nil)
  end
end

return StatusIndicator
