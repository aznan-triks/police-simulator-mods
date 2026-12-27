-- QOL-07: Callout Category Filter (HostAuthoritative).
-- Filters newly spawned ShiftCallout / EncounterCallout objects cleanly without penalty when
-- their category is disabled in [CalloutFilter]. All categories default to true (100% vanilla).
-- Zero FindAllOf scans, zero ReceiveTick hooks.
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local CalloutFilter = {}

local mod_cfg = nil
local handled_callouts = {}
local handled_count = 0

local MAX_HANDLED_CALLOUTS = 64
local SHIFT_CALLOUT_CLASS_PATH = "/Script/Boston.ShiftCallout"
local ENCOUNTER_CALLOUT_CLASS_PATH = "/Script/Boston.EncounterCallout"

local PROPOSED_CALLOUT_HOOKS = {
  "/Script/Boston.CalloutSystemComponent:HandleProposedCalloutChanged",
  "Function /Script/Boston.CalloutSystemComponent:HandleProposedCalloutChanged",
}

local function prune_handled_callouts(now_sec)
  local count = 0
  local oldest_id = nil
  local oldest_at = math.huge
  for id, ts in pairs(handled_callouts) do
    if (now_sec - ts) > 300.0 then
      handled_callouts[id] = nil
    else
      count = count + 1
      if ts < oldest_at then
        oldest_at = ts
        oldest_id = id
      end
    end
  end
  if count > MAX_HANDLED_CALLOUTS and oldest_id then
    handled_callouts[oldest_id] = nil
    count = count - 1
  end
  handled_count = count
end

local function resolve_callout_system()
  local gs = UEBridge.GetGameState()
  if UEBridge.IsValidObject(gs) then
    local ok_cs, cs = UEBridge.SafeInvoke(gs, "GetCalloutSystem")
    if ok_cs and UEBridge.IsValidObject(cs) then
      return cs
    end
  end
  return UEBridge.FindFirstCached("CalloutSystemComponent")
end

local function cancel_filtered_callout_cleanly(callout_obj, callout_name, category)
  local cancelled = false
  local cs = resolve_callout_system()

  -- 1. If this callout is currently proposed, decline it cleanly via CalloutSystemComponent.
  if UEBridge.IsValidObject(cs) then
    local proposed = UEBridge.SafeGetProperty(cs, "CurrentlyProposedEncounterCallout")
    if UEBridge.IsValidObject(proposed) and UEBridge.GetFullNameSafe(proposed) == callout_name then
      cancelled = UEBridge.SafeInvoke(cs, "DeclineCurrentlyProposedCallout") == true
      if not cancelled then
        cancelled = UEBridge.SafeInvoke(cs, "Ps_DeclineCurrentlyProposedEncounterCallout") == true
      end
    end
  end

  -- 2. Try direct penalty-free decline/end methods on the callout object.
  if not cancelled and UEBridge.IsValidObject(callout_obj) then
    cancelled = UEBridge.SafeInvoke(callout_obj, "DeclineCallout") == true
    if not cancelled then
      cancelled = UEBridge.SafeInvoke(callout_obj, "EndCallout") == true
    end
    if not cancelled then
      cancelled = UEBridge.SafeInvoke(callout_obj, "EndPassiveCallout") == true
    end
  end

  -- 3. Fallback if it became the active encounter callout on CalloutSystemComponent.
  if not cancelled and UEBridge.IsValidObject(cs) then
    local active = UEBridge.SafeGetProperty(cs, "CurrentlyActiveEncounterCallout")
    if UEBridge.IsValidObject(active) and UEBridge.GetFullNameSafe(active) == callout_name then
      cancelled = UEBridge.SafeInvoke(cs, "AbortCurrentlyActiveEncounterCallout") == true
    end
  end

  if mod_cfg and mod_cfg.CalloutFilter.LogFilteredCallouts then
    ModLog.Info(string.format(
      "CalloutFilter filtered category '%s' (%s, cancelled=%s).",
      tostring(category),
      tostring(callout_name),
      tostring(cancelled)
    ))
  end
end

local function evaluate_and_filter_callout(callout_obj)
  if not mod_cfg or not mod_cfg.CalloutFilter.Enabled then
    return
  end
  local sec = mod_cfg.CalloutFilter
  if not PatrolRules.has_any_callout_category_disabled(sec) then
    return
  end
  local allowed = UEBridge.CanRunModule("HostAuthoritative", mod_cfg) and UEBridge.HasServerAuthority()
  if not allowed then
    return
  end
  if not UEBridge.IsValidObject(callout_obj) then
    return
  end

  local full_name = UEBridge.GetFullNameSafe(callout_obj)
  if full_name == "<invalid>" or full_name == "<unknown>" or full_name:find("Default__", 1, true) then
    return
  end

  local now = UEBridge.now_sec()
  if handled_callouts[full_name] ~= nil then
    return
  end
  if handled_count >= MAX_HANDLED_CALLOUTS then
    prune_handled_callouts(now)
  end

  local category = PatrolRules.classify_callout_category(full_name)
  local should_filter = PatrolRules.should_filter_callout(category, true, sec)
  if not should_filter then
    return
  end

  handled_callouts[full_name] = now
  handled_count = handled_count + 1
  cancel_filtered_callout_cleanly(callout_obj, full_name, category)
end

local function on_new_callout(new_obj)
  if not mod_cfg or not mod_cfg.CalloutFilter.Enabled then
    return
  end
  if not PatrolRules.has_any_callout_category_disabled(mod_cfg.CalloutFilter) then
    return
  end
  UEBridge.SafeExecuteWithDelay(math.floor(150), function()
    evaluate_and_filter_callout(new_obj)
  end)
end

local function on_proposed_callout_changed(self_ctx)
  if not mod_cfg or not mod_cfg.CalloutFilter.Enabled then
    return
  end
  if not PatrolRules.has_any_callout_category_disabled(mod_cfg.CalloutFilter) then
    return
  end
  local cs = self_ctx:get()
  if not UEBridge.IsValidObject(cs) then
    return
  end
  local proposed = UEBridge.SafeGetProperty(cs, "CurrentlyProposedEncounterCallout")
  if UEBridge.IsValidObject(proposed) then
    evaluate_and_filter_callout(proposed)
  end
end

function CalloutFilter.init(cfg)
  mod_cfg = cfg
  handled_callouts = {}
  handled_count = 0

  local sec = cfg.CalloutFilter
  if not sec.Enabled then
    ModLog.Debug("CalloutFilter disabled in config.ini.")
    return
  end

  -- Zero runtime overhead when all callout categories remain enabled (100% vanilla default).
  if not PatrolRules.has_any_callout_category_disabled(sec) then
    ModLog.Debug("CalloutFilter all categories enabled (vanilla); skipping callout hooks.")
    return
  end

  UEBridge.SafeNotifyOnNewObject(SHIFT_CALLOUT_CLASS_PATH, on_new_callout)
  UEBridge.SafeNotifyOnNewObject(ENCOUNTER_CALLOUT_CLASS_PATH, on_new_callout)
  UEBridge.SafeRegisterHook("QOL07.ProposedCallout", PROPOSED_CALLOUT_HOOKS, nil, on_proposed_callout_changed)
end

return CalloutFilter
