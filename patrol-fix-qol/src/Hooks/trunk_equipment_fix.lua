-- INV-01: Trunk Equipment Disappearing (0) Fix (HostAuthoritative).
-- Prevents big tools retrieved from the patrol car trunk (Evidence Markers, Securing Poles,
-- Traffic Cones, Road Flares, Traffic Barriers) from getting stuck at count (0) in the tool
-- wheel when inventory/wheel is opened while GA_Tool_CarryBigTool_C is still loading its
-- RefillBigToolGameplayEffect.
-- Zero custom keybinds (100% automatic on GA_Tool_CarryBigTool_C activation/end).
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local TrunkEquipmentFix = {}

local mod_cfg = nil
local state = PatrolRules.create_trunk_fix_state()

local CARRY_BIG_TOOL_ACTIVATE_HOOKS = {
  "/Game/Core/Game/Abilities/Tools/GA_Tool_CarryBigTool.GA_Tool_CarryBigTool_C:K2_ActivateAbilityFromEvent",
  "Function /Game/Core/Game/Abilities/Tools/GA_Tool_CarryBigTool.GA_Tool_CarryBigTool_C:K2_ActivateAbilityFromEvent",
}

local CARRY_BIG_TOOL_END_HOOKS = {
  "/Game/Core/Game/Abilities/Tools/GA_Tool_CarryBigTool.GA_Tool_CarryBigTool_C:K2_OnEndAbility",
  "Function /Game/Core/Game/Abilities/Tools/GA_Tool_CarryBigTool.GA_Tool_CarryBigTool_C:K2_OnEndAbility",
}

-- Verified PlayerAttributeSet properties & OnRep callbacks in Boston-Win64-Shipping.exe.
local BIG_TOOL_SPECS = {
  {
    name = "EvidenceMarkers",
    tag = "Inventory.CarryingBigTool.EvidenceMarkers",
    count_prop = "NumberOfEvidenceMarkers",
    max_prop = "MaxNumberOfEvidenceMarkers",
    onrep = "OnRep_NumberOfEvidenceMarkers",
    default_max = 5,
  },
  {
    name = "SecurePoles",
    tag = "Inventory.CarryingBigTool.SecurePoles",
    count_prop = "NumberOfSecurePoles",
    max_prop = "MaxNumberOfSecurePoles",
    onrep = "OnRep_NumberOfSecurePoles",
    default_max = 4,
  },
  {
    name = "TrafficCones",
    tag = "Inventory.CarryingBigTool.TrafficCones",
    count_prop = "NumberOfTrafficCones",
    max_prop = "MaxNumberOfTrafficCones",
    onrep = "OnRep_NumberOfTrafficCones",
    default_max = 4,
  },
  {
    name = "RoadFlares",
    tag = "Inventory.CarryingBigTool.RoadFlares",
    count_prop = "NumberOfRoadFlares",
    max_prop = "MaxNumberOfRoadFlares",
    onrep = "OnRep_NumberOfRoadFlares",
    default_max = 4,
  },
  {
    name = "TrafficBarriers",
    tag = "Inventory.CarryingBigTool.TrafficBarriers",
    count_prop = "NumberOfTrafficBarriers",
    max_prop = "MaxNumberOfTrafficBarriers",
    onrep = "OnRep_NumberOfTrafficBarriers",
    default_max = 2,
  },
}

local function read_attribute_value(attr_set, prop_name)
  local raw, ok = UEBridge.SafeGetProperty(attr_set, prop_name)
  if not ok or raw == nil then
    return nil, nil
  end
  if type(raw) == "number" then
    return raw, "number"
  end
  local ok_cur, cur = pcall(function()
    return raw.CurrentValue
  end)
  if ok_cur and type(cur) == "number" then
    return cur, "struct"
  end
  local ok_base, base = pcall(function()
    return raw.BaseValue
  end)
  if ok_base and type(base) == "number" then
    return base, "struct"
  end
  return nil, nil
end

local function write_attribute_value(attr_set, prop_name, value, kind)
  if kind == "number" then
    return UEBridge.SafeSetProperty(attr_set, prop_name, value)
  end
  local raw, ok = UEBridge.SafeGetProperty(attr_set, prop_name)
  if not ok or raw == nil then
    return false
  end
  local ok_w = pcall(function()
    raw.BaseValue = value
    raw.CurrentValue = value
  end)
  if ok_w then
    UEBridge.SafeSetProperty(attr_set, prop_name, raw)
    return true
  end
  return false
end

local function resolve_player_attribute_set(ch)
  if not UEBridge.IsValidObject(ch) then
    return nil, nil
  end
  local asc = UEBridge.SafeGetProperty(ch, "AbilitySystemComponent")
  if not UEBridge.IsValidObject(asc) then
    return nil, nil
  end
  local attr_set = UEBridge.FindFirstCached("PlayerAttributeSet")
  if UEBridge.IsValidObject(attr_set) then
    return asc, attr_set
  end
  return asc, nil
end

local function check_and_recover_big_tools(ch, hinted_tag)
  if not mod_cfg or not mod_cfg.TrunkEquipmentFix.Enabled or not mod_cfg.TrunkEquipmentFix.PreventEmptyBigToolBug then
    return
  end
  if not UEBridge.CanRunModule("HostAuthoritative", mod_cfg) or not UEBridge.HasServerAuthority() then
    return
  end
  if not UEBridge.IsValidObject(ch) then
    ch = UEBridge.GetLocalPlayerCharacter()
  end
  local asc, attr_set = resolve_player_attribute_set(ch)
  if not UEBridge.IsValidObject(asc) or not UEBridge.IsValidObject(attr_set) then
    return
  end

  local now = UEBridge.now_sec()
  for _, spec in ipairs(BIG_TOOL_SPECS) do
    local carrying = false
    if type(hinted_tag) == "string" and hinted_tag == spec.tag then
      carrying = true
    else
      local ok_tag, has_tag = UEBridge.SafeInvoke(asc, "HasMatchingGameplayTag", { TagName = UEBridge.MakeFName(spec.tag) })
      if ok_tag and has_tag == true then
        carrying = true
      end
    end

    if carrying then
      local cur_val, cur_kind = read_attribute_value(attr_set, spec.count_prop)
      local max_val = read_attribute_value(attr_set, spec.max_prop)
      if type(max_val) ~= "number" or max_val <= 0 then
        max_val = spec.default_max
      end
      local decision = PatrolRules.evaluate_trunk_equipment_recovery(state, {
        is_host = true,
        carrying_tool = true,
        current_count = cur_val,
        max_count = max_val,
        tool_name = spec.name,
      }, now, mod_cfg.TrunkEquipmentFix)

      if decision.should_recover then
        local wrote = write_attribute_value(attr_set, spec.count_prop, decision.target_count, cur_kind)
        if wrote then
          UEBridge.SafeInvoke(attr_set, spec.onrep)
          PatrolRules.mark_trunk_equipment_recovered(state, now)
          ModLog.Info(string.format(
            "TrunkEquipmentFix recovered empty %s (0 -> %d) after trunk retrieval (total=%d).",
            spec.name,
            decision.target_count,
            state.recover_count
          ))
          return
        end
      end
    end
  end
end

local function on_carry_big_tool_event(self_ctx)
  if not mod_cfg or not mod_cfg.TrunkEquipmentFix.Enabled or not mod_cfg.TrunkEquipmentFix.PreventEmptyBigToolBug then
    return
  end
  local ab = self_ctx and self_ctx:get() or nil
  local ch = nil
  local hinted_tag = nil
  if UEBridge.IsValidObject(ab) then
    local ok_av, av = UEBridge.SafeInvoke(ab, "GetAvatarActorFromActorInfo")
    if ok_av and UEBridge.IsValidObject(av) then
      ch = av
    end
    local eq_tag = UEBridge.SafeGetProperty(ab, "EquipmentTag")
    if eq_tag ~= nil then
      local ok_tn, tn = pcall(function()
        return UEBridge.ToNameString(eq_tag.TagName or eq_tag)
      end)
      if ok_tn and type(tn) == "string" and tn ~= "" then
        hinted_tag = tn
      end
    end
  end
  local delay_ms = math.max(100, math.floor(mod_cfg.TrunkEquipmentFix.RecoverCheckDelayMs or 600))
  UEBridge.SafeExecuteWithDelay(delay_ms, function()
    check_and_recover_big_tools(ch, hinted_tag)
  end)
end

function TrunkEquipmentFix.init(cfg)
  mod_cfg = cfg
  state = PatrolRules.create_trunk_fix_state()

  if not cfg.TrunkEquipmentFix.Enabled then
    ModLog.Debug("TrunkEquipmentFix disabled in config.ini.")
    return
  end

  UEBridge.SafeRegisterHook("INV01.CarryBigToolActivate", CARRY_BIG_TOOL_ACTIVATE_HOOKS, nil, on_carry_big_tool_event)
  UEBridge.SafeRegisterHook("INV01.CarryBigToolEnd", CARRY_BIG_TOOL_END_HOOKS, nil, on_carry_big_tool_event)
end

return TrunkEquipmentFix
