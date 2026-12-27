-- QOL-01: One-Click Full Vehicle Search (HostAuthoritative).
-- Hooks real verified GA_SearchNpv_Base_C Blueprint functions (GatherEvidence / K2_ActivateAbility)
-- and chains remaining unsearched compartments (FrontLeft, FrontRight, BackLeft, BackRight, Trunk)
-- via NpvInventorySlotDataComponent:SearchAndGetInventorySlot, NpcInventoryComponent:SearchAndGetCarInventorySlot,
-- and GA_SearchNpv_Base_C:GatherEvidence / RegisterEvidence using exact EAbilityJustification enum checks.
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local VehicleSearch = {}

local mod_cfg = nil
local in_batch_search = false
local in_batch_search_until = 0
local in_batch_search_by_vehicle = {}
local searched_slots_by_vehicle = {}

-- Verified ExportMap functions on GA_SearchNpv_Base.uasset (legacy paths kept as fallback).
local SEARCH_GATHER_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpv_Base.GA_SearchNpv_Base_C:GatherEvidence",
  "Function /Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpv_Base.GA_SearchNpv_Base_C:GatherEvidence",
  "/Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpv_Base.GA_SearchNpv_Base_C:K2_OnEndAbility",
}

local SEARCH_SLOT_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpv_Base.GA_SearchNpv_Base_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpv_Base.GA_SearchNpv_Base_C:K2_ActivateAbility",
  "/Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpv_Base.GA_SearchNpv_Base_C:SearchAndGetCarInventorySlot",
}

local SEARCH_ILLEGAL_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpv.GA_SearchNpv_C:HasIllegalItem",
  "Function /Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpv.GA_SearchNpv_C:HasIllegalItem",
  "/Script/Boston.NpcInventoryComponent:SearchInventorySlotForIllegalItems",
  "/Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpv.GA_SearchNpv_C:SearchInventorySlotForIllegalItems",
}

local SLOT_TO_INTERACTION_NAME = {
  FrontLeft = "Interaction_FrontLeft",
  FrontRight = "Interaction_FrontRight",
  BackLeft = "Interaction_BackLeft",
  BackRight = "Interaction_BackRight",
  Trunk = "Interaction_Trunk",
}

-- Verified EVehicleDoor enum order in GA_SearchNpv_Base.uasset:
-- 0=None, 1=FrontLeft, 2=FrontRight, 3=BackLeft, 4=BackRight, 5=Trunk.
local VEHICLE_DOOR_ENUM_TO_SLOT = {
  [1] = "FrontLeft",
  [2] = "FrontRight",
  [3] = "BackLeft",
  [4] = "BackRight",
  [5] = "Trunk",
}

local JUSTIFIED_VEHICLE_TAGS = {
  "NPV.State.Empty.DriverArrested.Justified",
  "NPV.State.Empty.DriverArrested",
  "NPV.Border.SecondaryInspection",
  "NPV.State.Empty.AbandonedByDriver",
  "NPV.State.Empty.MinorAccident",
  "NPV.State.Empty.SingleDriver.SingleCarAccident",
  "NPV.State.Empty.UndrivableCarAccident",
}

local function normalize_slot_name(raw_name)
  if type(raw_name) == "number" then
    return VEHICLE_DOOR_ENUM_TO_SLOT[math.floor(raw_name)]
  end
  local s = UEBridge.ToNameString(raw_name)
  if s == "" then
    return nil
  end
  for _, canonical in ipairs(PatrolRules.VEHICLE_SLOTS) do
    if s == canonical or s == SLOT_TO_INTERACTION_NAME[canonical] or s:find(canonical, 1, true) then
      return canonical
    end
  end
  return nil
end

local function detect_is_truck(ability_obj)
  local full_name = UEBridge.GetFullNameSafe(ability_obj)
  return full_name:find("GA_SearchTruck", 1, true) ~= nil
end

-- Unpacks ExplainedAbilityJustification structs (.JustificationStatus) as well as raw EAbilityJustification enums.
local function is_justified_enum_value(val)
  if type(val) == "boolean" or type(val) == "number" then
    return PatrolRules.is_ability_justification_valid(val)
  end
  if type(val) == "userdata" or type(val) == "table" then
    local ok_field, inner = pcall(function()
      return val.JustificationStatus
    end)
    if ok_field and inner ~= nil and inner ~= val then
      if is_justified_enum_value(inner) then
        return true
      end
      local inner_str = string.lower(UEBridge.ToNameString(inner))
      if inner_str:find("unjustified", 1, true) then
        return false
      end
    end
  end
  if type(val) == "string" or type(val) == "userdata" then
    local name = UEBridge.ToNameString(val)
    return PatrolRules.is_ability_justification_valid(name)
  end
  return false
end

local function has_justified_vehicle_tag(vehicle)
  if not UEBridge.IsValidObject(vehicle) then
    return false
  end
  local asc = UEBridge.SafeGetProperty(vehicle, "AbilitySystemComponent")
  if not UEBridge.IsValidObject(asc) then
    return false
  end
  for _, tag_name in ipairs(JUSTIFIED_VEHICLE_TAGS) do
    local ok_t, has_tag = UEBridge.SafeInvoke(asc, "HasMatchingGameplayTag", { TagName = UEBridge.MakeFName(tag_name) })
    if ok_t and has_tag == true then
      return true
    end
  end
  return false
end

local function detect_is_justified(ability_obj, vehicle)
  if not UEBridge.IsValidObject(ability_obj) then
    return false
  end

  local ok_tag, tag_justified = UEBridge.SafeInvoke(ability_obj, "IsJustifiedFromGameplayTags")
  if ok_tag and type(tag_justified) == "boolean" then
    return tag_justified
  end

  local ok_fn, fn_status = UEBridge.SafeInvoke(ability_obj, "GetAbilityJustificationStatus")
  if ok_fn and fn_status ~= nil then
    if is_justified_enum_value(fn_status) then
      return true
    end
    local status_str = string.lower(UEBridge.ToNameString(fn_status))
    if status_str:find("unjustified", 1, true) then
      return false
    end
  end

  local status, ok = UEBridge.SafeGetProperty(ability_obj, "JustificationStatus")
  if ok and status ~= nil and is_justified_enum_value(status) then
    return true
  end

  local parent_status, ok_p = UEBridge.SafeGetProperty(ability_obj, "ParentJustificationStatus")
  if ok_p and parent_status ~= nil and is_justified_enum_value(parent_status) then
    return true
  end

  if has_justified_vehicle_tag(vehicle) then
    return true
  end

  return false
end

local function resolve_inventory_component(ability_obj)
  local vehicle = UEBridge.SafeGetProperty(ability_obj, "InteractibleNpv")
  if not UEBridge.IsValidObject(vehicle) then
    vehicle = UEBridge.SafeGetProperty(ability_obj, "Vehicle")
  end
  if not UEBridge.IsValidObject(vehicle) then
    vehicle = UEBridge.SafeGetProperty(ability_obj, "NpVehicle")
  end

  local slot_comp = UEBridge.SafeGetProperty(ability_obj, "InventorySlotDataComponent")
  if not UEBridge.IsValidObject(slot_comp) and UEBridge.IsValidObject(vehicle) then
    local ok, comp = UEBridge.SafeInvoke(vehicle, "GetNpvInventorySlotDataComponent")
    if ok and UEBridge.IsValidObject(comp) then
      slot_comp = comp
    end
  end
  if not UEBridge.IsValidObject(slot_comp) and UEBridge.IsValidObject(vehicle) then
    slot_comp = UEBridge.SafeGetProperty(vehicle, "NpvInventorySlotDataComponent")
  end

  local inv_comp = UEBridge.SafeGetProperty(ability_obj, "NpvInventoryComponent")
  if not UEBridge.IsValidObject(inv_comp) and UEBridge.IsValidObject(vehicle) then
    inv_comp = UEBridge.SafeGetProperty(vehicle, "NpvInventoryComponent")
  end

  -- Resolve driver's NpcInventoryComponent (owner of SearchAndGetCarInventorySlot in Boston-Win64-Shipping.exe).
  local driver_inv = nil
  local ok_drv, driver = UEBridge.SafeInvoke(ability_obj, "GetDriverOfSearchedVehicle")
  if not (ok_drv and UEBridge.IsValidObject(driver)) and UEBridge.IsValidObject(vehicle) then
    local ok_da, d_any = UEBridge.SafeInvoke(vehicle, "GetDriverAnySeat")
    if ok_da and UEBridge.IsValidObject(d_any) then
      driver = d_any
    end
  end
  if UEBridge.IsValidObject(driver) then
    local ok_ni, ni = UEBridge.SafeInvoke(driver, "GetNpcInventoryComponent")
    if ok_ni and UEBridge.IsValidObject(ni) then
      driver_inv = ni
    else
      driver_inv = UEBridge.SafeGetProperty(driver, "NpcInventoryComponent")
    end
  end

  return vehicle, slot_comp, inv_comp, driver_inv
end

local function prune_searched_vehicles(now)
  for veh_id, record in pairs(searched_slots_by_vehicle) do
    if (now - (record.at or 0)) > 600.0 then
      searched_slots_by_vehicle[veh_id] = nil
    end
  end
end

local function get_vehicle_searched_slots(veh_id, now)
  prune_searched_vehicles(now)
  local status = {}
  local record = veh_id and searched_slots_by_vehicle[veh_id] or nil
  for _, canonical in ipairs(PatrolRules.VEHICLE_SLOTS) do
    status[canonical] = (record ~= nil and record.slots[canonical] == true)
  end
  return status
end

local function mark_vehicle_slot_searched(veh_id, slot_name, now)
  if not veh_id or not slot_name then
    return
  end
  local record = searched_slots_by_vehicle[veh_id]
  if not record then
    record = { at = now, slots = {} }
    searched_slots_by_vehicle[veh_id] = record
  end
  record.at = now
  record.slots[slot_name] = true
end

-- UE4SS v4.0.0 requires exact UFunction argument counts and a Lua table for Out parameters
-- (InTargetVehicleInventorySlotComponent / FName slot, OutInventorySlotData).
local function execute_single_slot(ability_obj, slot_comp, inv_comp, driver_inv, veh_id, slot_name)
  local has_inv = UEBridge.IsValidObject(inv_comp)
  local has_driver_inv = UEBridge.IsValidObject(driver_inv)
  local has_ability = UEBridge.IsValidObject(ability_obj)
  local has_slot_comp = UEBridge.IsValidObject(slot_comp)
  if not has_inv and not has_driver_inv and not has_slot_comp and not has_ability then
    return false
  end

  local interaction_str = SLOT_TO_INTERACTION_NAME[slot_name] or slot_name
  local interaction_fname = UEBridge.MakeFName(interaction_str)
  local canonical_fname = UEBridge.MakeFName(slot_name)
  local out_slot_data = {}
  local ok = false

  local orig_slot_name = has_ability and UEBridge.SafeGetProperty(ability_obj, "NearestInventorySlotName") or nil
  local orig_inv_slot = has_ability and UEBridge.SafeGetProperty(ability_obj, "InventorySlot") or nil

  if has_ability then
    UEBridge.SafeSetProperty(ability_obj, "NearestInventorySlotName", interaction_fname)
  end

  -- 1. Verified primary path: NpvInventorySlotDataComponent:SearchAndGetInventorySlot(FName).
  if has_slot_comp then
    local ok_s1, res1 = UEBridge.SafeInvoke(slot_comp, "SearchAndGetInventorySlot", interaction_fname)
    if ok_s1 and res1 ~= nil then
      ok = true
      if has_ability then
        UEBridge.SafeSetProperty(ability_obj, "InventorySlot", res1)
      end
    end
    if not ok then
      local ok_s2, res2 = UEBridge.SafeInvoke(slot_comp, "SearchAndGetInventorySlot", canonical_fname)
      if ok_s2 and res2 ~= nil then
        ok = true
        if has_ability then
          UEBridge.SafeSetProperty(ability_obj, "InventorySlot", res2)
        end
      end
    end
    if not ok then
      ok = UEBridge.SafeInvoke(slot_comp, "SearchAndGetInventorySlot", interaction_fname, out_slot_data) == true
    end
    UEBridge.SafeInvoke(slot_comp, "SetSlotScanned", interaction_fname, true)
  end

  -- 2. Verified driver NpcInventoryComponent:SearchAndGetCarInventorySlot.
  if not ok and has_driver_inv and has_slot_comp then
    local ok_d1, res_d1 = UEBridge.SafeInvoke(driver_inv, "SearchAndGetCarInventorySlot", slot_comp, out_slot_data)
    if ok_d1 then
      ok = true
      if has_ability and res_d1 ~= nil then
        UEBridge.SafeSetProperty(ability_obj, "InventorySlot", res_d1)
      end
    end
  end

  -- 3. Additional inv_comp fallbacks.
  if not ok and has_inv then
    if has_slot_comp then
      ok = UEBridge.SafeInvoke(inv_comp, "SearchAndGetCarInventorySlot", slot_comp, out_slot_data) == true
    end
    if not ok then
      ok = UEBridge.SafeInvoke(inv_comp, "SearchAndGetInventorySlot", interaction_fname) == true
    end
    if not ok then
      ok = UEBridge.SafeInvoke(inv_comp, "SearchAndGetInventorySlot", interaction_fname, out_slot_data) == true
    end
    if not ok then
      ok = UEBridge.SafeInvoke(inv_comp, "SearchAndGetCarInventorySlot", interaction_fname, out_slot_data) == true
    end
  end

  if ok then
    mark_vehicle_slot_searched(veh_id, slot_name, UEBridge.now_sec())
    if has_driver_inv then
      UEBridge.SafeInvoke(driver_inv, "SearchInventorySlotForIllegalItems", interaction_fname)
    end
    if has_ability then
      UEBridge.SafeInvoke(ability_obj, "GatherEvidence")
      UEBridge.SafeInvoke(ability_obj, "RegisterEvidence")
      UEBridge.SafeInvoke(ability_obj, "RegisterEvidences")
    end
    ModLog.Debug(string.format("VehicleSearch processed slot %s (%s).", slot_name, interaction_str))
  else
    ModLog.Once(
      "vs_slot_sig:" .. slot_name,
      "WARN",
      string.format("VehicleSearch could not invoke SearchAndGetInventorySlot/SearchAndGetCarInventorySlot for %s.", interaction_str)
    )
  end

  -- Always restore original slot properties on the live ability so vanilla UI & door close stay clean.
  if has_ability then
    if orig_slot_name ~= nil then
      UEBridge.SafeSetProperty(ability_obj, "NearestInventorySlotName", orig_slot_name)
    end
    if orig_inv_slot ~= nil then
      UEBridge.SafeSetProperty(ability_obj, "InventorySlot", orig_inv_slot)
    end
  end
  return ok
end

-- Post-Hook on GA_SearchNpv_Base_C:GatherEvidence / K2_ActivateAbility so the initial slot finishes before chaining.
local function on_vehicle_search_post(self_ctx)
  local now = UEBridge.now_sec()
  if not mod_cfg or not mod_cfg.VehicleSearch.Enabled then
    return
  end

  local ability = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(ability) then
    return
  end

  local sec = mod_cfg.VehicleSearch
  local allowed, role, deny_reason = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  local is_host = (allowed == true)
  if not allowed and not sec.AllowGuestRequest then
    ModLog.Once(
      "vs_guest_skip",
      "INFO",
      string.format("VehicleSearch paused on Coop Guest (%s); set [Multiplayer] BothPlayersHaveMod = true when both players run the mod.", tostring(deny_reason))
    )
    return
  end

  local triggered_raw = UEBridge.SafeGetProperty(ability, "NearestInventorySlotName")
  local triggered_slot = normalize_slot_name(triggered_raw)
  if not triggered_slot then
    local door_enum = UEBridge.SafeGetProperty(ability, "NearestInventorySlot")
    triggered_slot = normalize_slot_name(door_enum)
  end
  local vehicle, slot_comp, inv_comp, driver_inv = resolve_inventory_component(ability)
  if not UEBridge.IsValidObject(vehicle) and not UEBridge.IsValidObject(slot_comp) then
    return
  end
  local veh_id = UEBridge.IsValidObject(vehicle) and UEBridge.GetFullNameSafe(vehicle) or UEBridge.GetFullNameSafe(slot_comp)
  local veh_batch_until = veh_id and in_batch_search_by_vehicle[veh_id] or 0
  if veh_batch_until > 0 and now < veh_batch_until then
    return
  end
  if veh_id and veh_batch_until > 0 and now >= veh_batch_until then
    in_batch_search_by_vehicle[veh_id] = nil
  end
  if in_batch_search and now >= in_batch_search_until then
    in_batch_search = false
  end
  if veh_id and triggered_slot then
    mark_vehicle_slot_searched(veh_id, triggered_slot, now)
  end
  local searched_map = get_vehicle_searched_slots(veh_id, now)

  local is_justified = detect_is_justified(ability, vehicle)
  local plan = PatrolRules.plan_vehicle_search(searched_map, triggered_slot, {
    is_host = is_host,
    is_truck = detect_is_truck(ability),
    is_justified = is_justified,
  }, sec)

  if #plan.slots == 0 then
    if plan.reason == "unjustified_search" then
      ModLog.Once("vs_unjust:" .. tostring(veh_id), "INFO", "VehicleSearch skipped unjustified vehicle search (" .. tostring(veh_id) .. "); set RequireJustifiedSearch = false to override.")
    else
      ModLog.Debug("VehicleSearch skipped: " .. tostring(plan.reason))
    end
    return
  end

  ModLog.Info(string.format(
    "VehicleSearch chaining %d remaining compartment(s) (mode=%s, triggered=%s, vehicle=%s).",
    #plan.slots,
    plan.mode,
    tostring(triggered_slot or "unknown"),
    UEBridge.GetFullNameSafe(vehicle)
  ))

  if plan.mode == "instant" then
    in_batch_search_by_vehicle[veh_id] = now + 5.0
    UEBridge.SafeCall("VehicleSearch.InstantBatch", function()
      for _, step in ipairs(plan.slots) do
        execute_single_slot(ability, slot_comp, inv_comp, driver_inv, veh_id, step.slot)
      end
    end)
    in_batch_search_by_vehicle[veh_id] = nil
    return
  end

  local max_delay_ms = 0
  for _, step in ipairs(plan.slots) do
    local d = math.max(0, math.floor(step.delay_ms or 0))
    if d > max_delay_ms then
      max_delay_ms = d
    end
  end

  in_batch_search_by_vehicle[veh_id] = now + (max_delay_ms / 1000.0) + 5.0
  local remaining = #plan.slots

  for _, step in ipairs(plan.slots) do
    local delay_ms = math.max(0, math.floor(step.delay_ms or 0))
    local scheduled = UEBridge.SafeExecuteWithDelay(delay_ms, function()
      local ok_step = pcall(function()
        execute_single_slot(ability, slot_comp, inv_comp, driver_inv, veh_id, step.slot)
      end)
      if not ok_step then
        ModLog.Once("vs_seq_err:" .. step.slot, "WARN", "VehicleSearch sequential slot step failed: " .. tostring(step.slot))
      end
      remaining = remaining - 1
      if remaining <= 0 then
        in_batch_search_by_vehicle[veh_id] = nil
      end
    end)
    if not scheduled then
      remaining = remaining - 1
      if remaining <= 0 then
        in_batch_search_by_vehicle[veh_id] = nil
      end
    end
  end
end

function VehicleSearch.init(cfg)
  mod_cfg = cfg
  in_batch_search = false
  in_batch_search_until = 0
  in_batch_search_by_vehicle = {}
  searched_slots_by_vehicle = {}

  if not cfg.VehicleSearch.Enabled then
    ModLog.Debug("VehicleSearch disabled in config.ini.")
    return
  end

  -- Post-Hook on verified GA_SearchNpv_Base_C:GatherEvidence so the initial slot completes before chaining.
  UEBridge.SafeRegisterHook("QOL01.SearchNpvGather", SEARCH_GATHER_HOOKS, nil, on_vehicle_search_post)
  UEBridge.SafeRegisterHook("QOL01.SearchNpvBase", SEARCH_SLOT_HOOKS, nil, on_vehicle_search_post)
  UEBridge.SafeRegisterHook("QOL01.SearchNpvIllegal", SEARCH_ILLEGAL_HOOKS, nil, function()
    ModLog.Debug("VehicleSearch illegal item check observed (post).")
  end)
end

return VehicleSearch
