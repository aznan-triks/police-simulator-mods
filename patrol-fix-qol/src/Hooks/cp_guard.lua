-- ARR-01 / ARR-03 / ARR-04 / CP-01..06: Conduct Points False-Positive Guard (HostAuthoritative).
-- Uses only confirmed Boston symbols (ConductPoints, GetConductPoints, ConductPointDeductionMode,
-- SetConductPointDeductionMode, OnConductPointsChanged, OnRep_ConductPoints, WBP_Score,
-- GA_FriskNpc, GA_SearchNpc, GA_SearchNpc_Base, GA_Handcuff, GA_Handcuff_PossessionHeroin,
-- GA_Handcuff_OpenWarrant [game tag typo: OpenWarant], GA_Handcuff_StolenID, GA_Handcuff_StolenCar,
-- GA_DUI_AlcoholTest, GA_DUI_DrugTest, GA_ReleaseBase, GA_CallTow_*, GA_Tool_Gun_Aiming,
-- GA_RangedWeapon_Aiming, GetDriverOfVehicle, bIsUsingStolenId, bIsReportedStolen).
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local ConductPointsGuard = {}

local mod_cfg = nil
local state = PatrolRules.create_cp_guard_state()
local last_known_cp = nil
local pending_refund_until = 0
local pending_refund_reason = nil
local is_restoring_cp = false

local FRISK_SEARCH_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_FriskNpc.GA_FriskNpc_C:SearchInventory",
  "Function /Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_FriskNpc.GA_FriskNpc_C:SearchInventory",
  "/Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_FriskNpc.GA_FriskNpc_C:SearchInventorySlotForIllegalItems",
  "Function /Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_FriskNpc.GA_FriskNpc_C:SearchInventorySlotForIllegalItems",
}

local FRISK_END_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_FriskNpc.GA_FriskNpc_C:K2_OnEndAbility",
  "Function /Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_FriskNpc.GA_FriskNpc_C:K2_OnEndAbility",
}

local SEARCH_NPC_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpc.GA_SearchNpc_C:SearchInventory",
  "Function /Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpc.GA_SearchNpc_C:SearchInventory",
  "/Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpc.GA_SearchNpc_C:SearchInventorySlotForIllegalItems",
  "Function /Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpc.GA_SearchNpc_C:SearchInventorySlotForIllegalItems",
}

local SEARCH_NPC_BASE_END_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpc_Base.GA_SearchNpc_Base_C:K2_OnEndAbility",
  "Function /Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpc_Base.GA_SearchNpc_Base_C:K2_OnEndAbility",
}

local HANDCUFF_JUST_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/Handcuffing/GA_Handcuff.GA_Handcuff_C:ApplyGameplayEffectByJustification",
  "Function /Game/Core/Game/Abilities/Actions/Handcuffing/GA_Handcuff.GA_Handcuff_C:ApplyGameplayEffectByJustification",
}

local HANDCUFF_ACTIVATE_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/Handcuffing/GA_Handcuff.GA_Handcuff_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/Handcuffing/GA_Handcuff.GA_Handcuff_C:K2_ActivateAbility",
}

local HANDCUFF_HEROIN_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_PossessionHeroin.GA_Handcuff_PossessionHeroin_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_PossessionHeroin.GA_Handcuff_PossessionHeroin_C:K2_ActivateAbility",
}

local HANDCUFF_FENTANYL_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_PossessionFentanyl.GA_Handcuff_PossessionFentanyl_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_PossessionFentanyl.GA_Handcuff_PossessionFentanyl_C:K2_ActivateAbility",
}

local HANDCUFF_DUI_HEROIN_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_DUI_Heroin.GA_Handcuff_DUI_Heroin_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_DUI_Heroin.GA_Handcuff_DUI_Heroin_C:K2_ActivateAbility",
}

local EXTRA_DRUG_HANDCUFF_HOOKS = {
  { id = "ARR04.HandcuffCocaine", paths = { "/Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_PossessionCocaine.GA_Handcuff_PossessionCocaine_C:K2_ActivateAbility" } },
  { id = "ARR04.HandcuffCannabis", paths = { "/Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_PossessionCannabis.GA_Handcuff_PossessionCannabis_C:K2_ActivateAbility" } },
  { id = "ARR04.HandcuffAmphetamine", paths = { "/Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_PossessionAmphetamine.GA_Handcuff_PossessionAmphetamine_C:K2_ActivateAbility" } },
  { id = "ARR04.HandcuffLSD", paths = { "/Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_PossessionLSD.GA_Handcuff_PossessionLSD_C:K2_ActivateAbility" } },
  { id = "ARR04.HandcuffMDMA", paths = { "/Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_PossessionMDMA.GA_Handcuff_PossessionMDMA_C:K2_ActivateAbility" } },
  { id = "ARR04.HandcuffPsilocybin", paths = { "/Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_PossessionPsilocybin.GA_Handcuff_PossessionPsilocybin_C:K2_ActivateAbility" } },
}

-- Note: official game GameplayTag / row name uses single-r typo: Ability.Handcuffing.OpenWarant / ArrestForOpenWarant.
local HANDCUFF_WARRANT_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_OpenWarrant.GA_Handcuff_OpenWarrant_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_OpenWarrant.GA_Handcuff_OpenWarrant_C:K2_ActivateAbility",
}

local HANDCUFF_STOLEN_ID_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_StolenID.GA_Handcuff_StolenID_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_StolenID.GA_Handcuff_StolenID_C:K2_ActivateAbility",
}

local HANDCUFF_STOLEN_CAR_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_StolenCar.GA_Handcuff_StolenCar_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/Handcuffing/HandCuffReasons/GA_Handcuff_StolenCar.GA_Handcuff_StolenCar_C:K2_ActivateAbility",
}

local DUI_ALCOHOL_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/DUI/GA_DUI_AlcoholTest.GA_DUI_AlcoholTest_C:IsTestPositive",
  "Function /Game/Core/Game/Abilities/Actions/DUI/GA_DUI_AlcoholTest.GA_DUI_AlcoholTest_C:IsTestPositive",
  "/Game/Core/Game/Abilities/Actions/DUI/GA_DUI_AlcoholTest.GA_DUI_AlcoholTest_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/DUI/GA_DUI_AlcoholTest.GA_DUI_AlcoholTest_C:K2_ActivateAbility",
}

local DUI_DRUG_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/DUI/GA_DUI_DrugTest.GA_DUI_DrugTest_C:IsTestPositive",
  "Function /Game/Core/Game/Abilities/Actions/DUI/GA_DUI_DrugTest.GA_DUI_DrugTest_C:IsTestPositive",
  "/Game/Core/Game/Abilities/Actions/DUI/GA_DUI_DrugTest.GA_DUI_DrugTest_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/DUI/GA_DUI_DrugTest.GA_DUI_DrugTest_C:K2_ActivateAbility",
}

local RELEASE_ACTIVATE_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/GA_ReleaseBase.GA_ReleaseBase_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/GA_ReleaseBase.GA_ReleaseBase_C:K2_ActivateAbility",
}

local RELEASE_END_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/GA_ReleaseBase.GA_ReleaseBase_C:ClearEncounters",
  "Function /Game/Core/Game/Abilities/Actions/GA_ReleaseBase.GA_ReleaseBase_C:ClearEncounters",
  "/Game/Core/Game/Abilities/Actions/GA_ReleaseBase.GA_ReleaseBase_C:K2_EndAbility",
  "Function /Game/Core/Game/Abilities/Actions/GA_ReleaseBase.GA_ReleaseBase_C:K2_EndAbility",
}

local TOW_BASE_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/CallingTowTruck/GA_CallTow_Base.GA_CallTow_Base_C:HandleTowCallFinished",
  "Function /Game/Core/Game/Abilities/Actions/CallingTowTruck/GA_CallTow_Base.GA_CallTow_Base_C:HandleTowCallFinished",
  "/Game/Core/Game/Abilities/Actions/CallingTowTruck/GA_CallTow_Base.GA_CallTow_Base_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/CallingTowTruck/GA_CallTow_Base.GA_CallTow_Base_C:K2_ActivateAbility",
}

local TOW_CRASHED_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/CallingTowTruck/GA_CallTowTruckOnCrashedCar.GA_CallTowTruckOnCrashedCar_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/CallingTowTruck/GA_CallTowTruckOnCrashedCar.GA_CallTowTruckOnCrashedCar_C:K2_ActivateAbility",
}

local TOW_STANDING_CAR_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/CallingTowTruck/GA_CallTowTruckOnStandingCar.GA_CallTowTruckOnStandingCar_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/CallingTowTruck/GA_CallTowTruckOnStandingCar.GA_CallTowTruckOnStandingCar_C:K2_ActivateAbility",
}

local TOW_STANDING_TRUCK_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/CallingTowTruck/GA_CallTowTruckOnStandingTruck.GA_CallTowTruckOnStandingTruck_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/CallingTowTruck/GA_CallTowTruckOnStandingTruck.GA_CallTowTruckOnStandingTruck_C:K2_ActivateAbility",
}

local AIM_GUN_TARGET_HOOKS = {
  "/Game/Core/Game/Abilities/Tools/Gun/GA_Tool_Gun_Aiming.GA_Tool_Gun_Aiming_C:OnAimTargetActorChanged_Event",
  "Function /Game/Core/Game/Abilities/Tools/Gun/GA_Tool_Gun_Aiming.GA_Tool_Gun_Aiming_C:OnAimTargetActorChanged_Event",
}

local AIM_RANGED_START_HOOKS = {
  "/Game/Core/Game/Abilities/Tools/GA_RangedWeapon_Aiming.GA_RangedWeapon_Aiming_C:BlueprintStartAimingAt",
  "Function /Game/Core/Game/Abilities/Tools/GA_RangedWeapon_Aiming.GA_RangedWeapon_Aiming_C:BlueprintStartAimingAt",
}

local TASER_SHOOT_HOOKS = {
  "/Game/Core/Game/Abilities/Tools/TaserGun/GA_Tool_TaserGun_Shooting.GA_Tool_TaserGun_Shooting_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Tools/TaserGun/GA_Tool_TaserGun_Shooting.GA_Tool_TaserGun_Shooting_C:K2_ActivateAbility",
}

local SCORE_CP_ABSOLUTE_HOOKS = {
  "/Game/Core/Game/GUI/Shift/WBP_Score.WBP_Score_C:OnConductPointsChanged_Event",
  "Function /Game/Core/Game/GUI/Shift/WBP_Score.WBP_Score_C:OnConductPointsChanged_Event",
}

local SHIFT_COMP_REP_CP_HOOKS = {
  "/Script/Boston.ShiftSystemComponent:OnRep_ConductPoints",
  "Function /Script/Boston.ShiftSystemComponent:OnRep_ConductPoints",
}

local SHIFT_COMP_CHANGED_HOOKS = {
  "/Script/Boston.ShiftSystemComponent:OnConductPointsChanged",
  "Function /Script/Boston.ShiftSystemComponent:OnConductPointsChanged",
}

local SHIFT_STARTED_HOOKS = {
  "/Game/Core/Application/BP_GameState.BP_GameState_C:HandleShiftStarted",
  "Function /Game/Core/Application/BP_GameState.BP_GameState_C:HandleShiftStarted",
}

local function read_actor_pos(actor)
  if not UEBridge.IsValidObject(actor) then
    return nil
  end
  local ok, loc = UEBridge.SafeInvoke(actor, "K2_GetActorLocation")
  if not ok or loc == nil then
    return nil
  end
  local ok_xyz, x, y, z = pcall(function()
    return loc.X or loc.x, loc.Y or loc.y, loc.Z or loc.z
  end)
  if not ok_xyz or type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number" then
    return nil
  end
  return { x = x, y = y, z = z }
end

local function resolve_target_actor(ability_obj)
  if not UEBridge.IsValidObject(ability_obj) then
    return nil
  end
  local ok_npc, npc = UEBridge.SafeInvoke(ability_obj, "GetInteractibleNpc")
  if ok_npc and UEBridge.IsValidObject(npc) then
    return npc
  end
  for _, prop in ipairs({ "InteractibleActor", "AimTargetNpc", "AimTarget", "InteractibleNpv" }) do
    local actor = UEBridge.SafeGetProperty(ability_obj, prop)
    if UEBridge.IsValidObject(actor) then
      return actor
    end
  end
  return nil
end

local function resolve_target_id(ability_obj)
  local actor = resolve_target_actor(ability_obj)
  return UEBridge.IsValidObject(actor) and UEBridge.GetFullNameSafe(actor) or nil
end

local function read_current_conduct_points(shift_comp)
  local comp = UEBridge.IsValidObject(shift_comp) and shift_comp or UEBridge.FindFirstCached("ShiftSystemComponent")
  if UEBridge.IsValidObject(comp) then
    local ok_g, val_g = UEBridge.SafeInvoke(comp, "GetConductPoints")
    if ok_g and type(val_g) == "number" then
      return val_g, comp
    end
    local val_p, ok_p = UEBridge.SafeGetProperty(comp, "ConductPoints")
    if ok_p and type(val_p) == "number" then
      return val_p, comp
    end
  end
  local score_widget = UEBridge.FindFirstCached("WBP_Score_C")
  if UEBridge.IsValidObject(score_widget) then
    local ok_w, val_w = UEBridge.SafeInvoke(score_widget, "GetConductPoints")
    if ok_w and type(val_w) == "number" then
      return val_w, comp
    end
  end
  return nil, comp
end

local function initialize_shift_cp_baseline()
  local cp = read_current_conduct_points(nil)
  if type(cp) == "number" then
    last_known_cp = cp
    ModLog.Debug(string.format("ConductPointsGuard initialized shift CP baseline: %d.", math.floor(cp)))
  end
end

local function arm_cp_refund_window(reason, duration_sec)
  if last_known_cp == nil then
    initialize_shift_cp_baseline()
  end
  pending_refund_until = UEBridge.now_sec() + (duration_sec or 3.0)
  pending_refund_reason = reason
end

-- Restores ConductPoints using confirmed ShiftSystemComponent symbols (ConductPoints + OnRep_ConductPoints).
-- Emits a single WARN via ModLog.Once if restoration cannot be applied.
local function try_restore_conduct_points(target_cp, delta_to_restore, reason)
  if type(delta_to_restore) ~= "number" or delta_to_restore <= 0 or type(target_cp) ~= "number" then
    return false
  end
  if not UEBridge.HasServerAuthority() then
    ModLog.Once("cp_skip_non_auth", "DEBUG", "ConductPointsGuard skipped direct ConductPoints write without server authority.")
    return false
  end
  local gs = UEBridge.GetGameState()
  if not UEBridge.IsValidObject(gs) then
    return false
  end
  local shift_comp = UEBridge.FindFirstCached("ShiftSystemComponent")
  local restored = false
  if UEBridge.IsValidObject(shift_comp) then
    local saved_mode, ok_mode = UEBridge.SafeGetProperty(shift_comp, "ConductPointDeductionMode")
    is_restoring_cp = true
    local ok_set = UEBridge.SafeSetProperty(shift_comp, "ConductPoints", target_cp)
    if ok_set then
      UEBridge.SafeInvoke(shift_comp, "OnRep_ConductPoints")
      local readback = read_current_conduct_points(shift_comp)
      restored = (type(readback) == "number") and (readback >= target_cp)
    end
    if ok_mode and saved_mode ~= nil then
      UEBridge.SafeInvoke(shift_comp, "SetConductPointDeductionMode", saved_mode)
    end
    is_restoring_cp = false
  end

  if restored then
    last_known_cp = target_cp
    PatrolRules.mark_cp_protected(state)
    if mod_cfg and mod_cfg.ConductPointsGuard.LogSuppressedPenalties then
      ModLog.Info(string.format(
        "ConductPointsGuard restored +%d CP false-positive deduction (reason=%s, total=%d).",
        math.floor(delta_to_restore),
        tostring(reason),
        state.protected_count
      ))
    end
  else
    ModLog.Once(
      "cp_restore_failed",
      "WARN",
      string.format("ConductPointsGuard could not restore +%d CP on ShiftSystemComponent (reason=%s); inspect [Probe] output.", math.floor(delta_to_restore), tostring(reason))
    )
  end
  return restored
end

local function is_illegal_weapon_evidence_name(name_str)
  if type(name_str) ~= "string" or name_str == "" then
    return false
  end
  local lower = string.lower(name_str)
  return lower:find("transportingillegalweapons", 1, true) ~= nil
    or lower:find("illegalweapon", 1, true) ~= nil
end

local function is_illegal_drug_evidence_name(name_str)
  if type(name_str) ~= "string" or name_str == "" then
    return false
  end
  local lower = string.lower(name_str)
  return lower:find("possessingheroin", 1, true) ~= nil
    or lower:find("heroin", 1, true) ~= nil
    or lower:find("cocaine", 1, true) ~= nil
    or lower:find("amphetamine", 1, true) ~= nil
    or lower:find("cannabis", 1, true) ~= nil
    or lower:find("psilocybin", 1, true) ~= nil
    or lower:find("mdma", 1, true) ~= nil
    or lower:find("lsd", 1, true) ~= nil
    or lower:find("drug", 1, true) ~= nil
end

local function match_evidence_value(val, predicate)
  if val == nil then
    return false
  end
  local t = type(val)
  if t == "string" then
    return predicate(val)
  end
  if t == "userdata" then
    local ok_arr, arr_num = pcall(function()
      if val.GetArrayNum ~= nil then
        return val:GetArrayNum()
      end
      return nil
    end)
    if ok_arr and type(arr_num) == "number" then
      for i = 1, arr_num do
        local ok_item, item = pcall(function()
          return val[i]
        end)
        if ok_item and item ~= nil then
          if predicate(UEBridge.ToNameString(item)) then
            return true
          end
          local ok_cat, cat = pcall(function()
            return item.Category or item.EvidenceCategory or item.ViolationEvidenceCategory
          end)
          if ok_cat and cat ~= nil and predicate(UEBridge.ToNameString(cat)) then
            return true
          end
        end
      end
      return false
    end
    return predicate(UEBridge.ToNameString(val))
  end
  if t == "table" then
    for _, item in pairs(val) do
      if predicate(UEBridge.ToNameString(item)) then
        return true
      end
    end
  end
  return false
end

-- Explicitly filters FoundEvidence for EViolationEvidenceCategory::TransportingIllegalWeapons
-- without falsely rejecting numeric enum value 0.
local function has_illegal_weapon_evidence(val)
  return match_evidence_value(val, is_illegal_weapon_evidence_name)
end

-- Explicitly filters FoundEvidence for drug possession evidence (EViolationEvidenceCategory::PossessingHeroin, etc.).
local function has_illegal_drug_evidence(val)
  return match_evidence_value(val, is_illegal_drug_evidence_name)
end

local function record_driver_vehicle_link(npc, veh, now)
  local resolved_npc = UEBridge.IsValidObject(npc) and npc or nil
  local resolved_veh = UEBridge.IsValidObject(veh) and veh or nil
  if not resolved_veh and resolved_npc then
    local ok_v, drv_veh = UEBridge.SafeInvoke(resolved_npc, "GetDrivingVehicle")
    if ok_v and UEBridge.IsValidObject(drv_veh) then
      resolved_veh = drv_veh
    end
  end
  if not resolved_npc and resolved_veh then
    local ok_d, drv_npc = UEBridge.SafeInvoke(resolved_veh, "GetDriverOfVehicle")
    if ok_d and UEBridge.IsValidObject(drv_npc) then
      resolved_npc = drv_npc
    end
  end
  local npc_id = resolved_npc and UEBridge.GetFullNameSafe(resolved_npc) or nil
  local veh_id = resolved_veh and UEBridge.GetFullNameSafe(resolved_veh) or nil
  if npc_id and veh_id then
    PatrolRules.record_self_defense_driver_vehicle(state, npc_id, veh_id, now)
    ModLog.Debug("ConductPointsGuard linked self-defense driver (" .. npc_id .. ") -> vehicle (" .. veh_id .. ").")
  end
  return npc_id, veh_id
end

-- Post-Hook on SearchInventorySlotForIllegalItems / K2_OnEndAbility so FoundEvidence is already populated.
local function on_frisk_or_search_post(self_ctx)
  if not mod_cfg or not mod_cfg.ConductPointsGuard.Enabled then
    return
  end
  local sec = mod_cfg.ConductPointsGuard
  if not sec.GuardFriskIllegalWeapon and not sec.GuardLegalSearchDrugs then
    return
  end
  local allowed = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  if not allowed then
    return
  end
  local ab = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(ab) then
    return
  end
  local found_ev = UEBridge.SafeGetProperty(ab, "FoundEvidence")
  local npc_id = resolve_target_id(ab)
  if not npc_id then
    return
  end
  local now = UEBridge.now_sec()
  if sec.GuardFriskIllegalWeapon and has_illegal_weapon_evidence(found_ev) then
    PatrolRules.record_frisk_illegal_weapon(state, npc_id, now)
    ModLog.Debug("ConductPointsGuard recorded TransportingIllegalWeapons evidence for " .. npc_id)
  end
  if sec.GuardLegalSearchDrugs and has_illegal_drug_evidence(found_ev) then
    PatrolRules.record_frisk_illegal_drugs(state, npc_id, now)
    ModLog.Debug("ConductPointsGuard recorded illegal drug possession evidence for " .. npc_id)
  end
end

local on_handcuff_heroin
local on_handcuff_open_warrant
local on_handcuff_stolen_id
local on_handcuff_stolen_car

local function on_handcuff(self_ctx)
  if not mod_cfg or not mod_cfg.ConductPointsGuard.Enabled then
    return
  end
  local allowed = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  if not allowed then
    return
  end
  local ab = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(ab) then
    return
  end
  -- Child handcuff Blueprints inherit K2_ActivateAbility from GA_Handcuff_C: dispatch by runtime class name.
  local ab_name = UEBridge.GetFullNameSafe(ab)
  if ab_name:find("PossessionHeroin", 1, true) ~= nil and on_handcuff_heroin then
    on_handcuff_heroin(self_ctx)
  elseif (ab_name:find("OpenWarrant", 1, true) ~= nil or ab_name:find("OpenWarant", 1, true) ~= nil) and on_handcuff_open_warrant then
    on_handcuff_open_warrant(self_ctx)
  elseif ab_name:find("StolenID", 1, true) ~= nil and on_handcuff_stolen_id then
    on_handcuff_stolen_id(self_ctx)
  elseif ab_name:find("StolenCar", 1, true) ~= nil and on_handcuff_stolen_car then
    on_handcuff_stolen_car(self_ctx)
  end

  local npc_id = resolve_target_id(ab)
  local decision = PatrolRules.evaluate_cp_guard(state, {
    is_host = true,
    event_kind = "handcuff_illegal_weapon",
    npc_id = npc_id,
  }, UEBridge.now_sec(), mod_cfg.ConductPointsGuard)

  if decision.should_protect then
    arm_cp_refund_window(decision.reason, 4.0)
    if mod_cfg.ConductPointsGuard.LogSuppressedPenalties then
      ModLog.Info("ConductPointsGuard armed frisk-weapon protection for handcuffing (" .. tostring(npc_id) .. ").")
    end
  end
end

-- Index released NPC, its position, and any associated vehicle so post-release tow matches reliably.
local function on_release(self_ctx)
  if not mod_cfg or not mod_cfg.ConductPointsGuard.Enabled or not mod_cfg.ConductPointsGuard.GuardPostReleaseTow then
    return
  end
  local allowed = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  if not allowed then
    return
  end
  local ab = self_ctx:get()
  if not UEBridge.IsValidObject(ab) then
    return
  end
  local npc = resolve_target_actor(ab)
  local npc_id = UEBridge.IsValidObject(npc) and UEBridge.GetFullNameSafe(npc) or nil
  local release_pos = read_actor_pos(npc)

  local vehicle = nil
  local ok_sit, is_in_veh = UEBridge.SafeInvoke(ab, "IsAbilityTargetNpcSittingInVehicle")
  if UEBridge.IsValidObject(npc) and (not ok_sit or is_in_veh ~= false) then
    local ok_drv, drv_veh = UEBridge.SafeInvoke(npc, "GetDrivingVehicle")
    if ok_drv and UEBridge.IsValidObject(drv_veh) then
      vehicle = drv_veh
    end
  end
  if not UEBridge.IsValidObject(vehicle) then
    local npv = UEBridge.SafeGetProperty(ab, "InteractibleNpv")
    if UEBridge.IsValidObject(npv) then
      vehicle = npv
    end
  end
  local vehicle_id = UEBridge.IsValidObject(vehicle) and UEBridge.GetFullNameSafe(vehicle) or nil
  if release_pos == nil and UEBridge.IsValidObject(vehicle) then
    release_pos = read_actor_pos(vehicle)
  end

  if npc_id or vehicle_id or release_pos then
    PatrolRules.record_npc_release(state, npc_id, UEBridge.now_sec(), release_pos, vehicle_id)
  end
end

local function on_tow_after_release(self_ctx)
  if not mod_cfg or not mod_cfg.ConductPointsGuard.Enabled then
    return
  end
  local allowed = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  if not allowed then
    return
  end
  local ab = self_ctx:get()
  if not UEBridge.IsValidObject(ab) then
    return
  end
  local veh = resolve_target_actor(ab)
  local entity_id = UEBridge.IsValidObject(veh) and UEBridge.GetFullNameSafe(veh) or nil
  local veh_pos = read_actor_pos(veh)
  local now = UEBridge.now_sec()
  local decision = PatrolRules.evaluate_cp_guard(state, {
    is_host = true,
    event_kind = "tow_after_release",
    entity_id = entity_id,
    vehicle_pos = veh_pos,
  }, now, mod_cfg.ConductPointsGuard)

  if not decision.should_protect and mod_cfg.ConductPointsGuard.GuardSelfDefenseDriverVehicle then
    local driver_id = nil
    if UEBridge.IsValidObject(veh) then
      local ok_drv, drv_npc = UEBridge.SafeInvoke(veh, "GetDriverOfVehicle")
      if ok_drv and UEBridge.IsValidObject(drv_npc) then
        driver_id = UEBridge.GetFullNameSafe(drv_npc)
      end
    end
    decision = PatrolRules.evaluate_cp_guard(state, {
      is_host = true,
      event_kind = "self_defense_driver_vehicle",
      vehicle_id = entity_id,
      npc_id = driver_id,
    }, now, mod_cfg.ConductPointsGuard)
  end

  if not decision.should_protect and mod_cfg.ConductPointsGuard.GuardAccidentDuiAndStolenCar then
    local stolen_ab, ok_sab = UEBridge.SafeGetProperty(ab, "bIsReportedStolen")
    local stolen_veh, ok_sveh = UEBridge.SafeGetProperty(veh, "bIsReportedStolen")
    local is_stolen = (ok_sab and stolen_ab == true) or (ok_sveh and stolen_veh == true)
    if is_stolen then
      decision = PatrolRules.evaluate_cp_guard(state, {
        is_host = true,
        event_kind = "handcuff_stolen_car",
        is_reported_stolen = true,
      }, now, mod_cfg.ConductPointsGuard)
    end
  end

  if decision.should_protect then
    arm_cp_refund_window(decision.reason, 4.0)
    if mod_cfg.ConductPointsGuard.LogSuppressedPenalties then
      ModLog.Info("ConductPointsGuard armed tow protection (" .. tostring(entity_id) .. ", reason=" .. tostring(decision.reason) .. ").")
    end
  end
end

local function detect_aim_is_threatening(ab)
  local threat_val, ok_threat = UEBridge.SafeGetProperty(ab, "bIsAimingAtThreateningNpc")
  if ok_threat and type(threat_val) == "boolean" then
    return threat_val
  end
  -- GA_RangedWeapon_Aiming (Taser/ranged) lacks bIsAimingAtThreateningNpc; inspect JustificationStatus.
  local just_val, ok_j = UEBridge.SafeGetProperty(ab, "JustificationStatus")
  if ok_j and just_val ~= nil then
    local s = string.lower(UEBridge.ToNameString(just_val))
    if s:find("unjustified", 1, true) then
      return false
    end
    if s:find("justified", 1, true) then
      return true
    end
  end
  return false
end

local function on_aim_target_changed(self_ctx)
  if not mod_cfg or not mod_cfg.ConductPointsGuard.Enabled or not mod_cfg.ConductPointsGuard.GuardAimPedestrianCross then
    return
  end
  local allowed = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  if not allowed then
    return
  end
  local ab = self_ctx:get()
  if not UEBridge.IsValidObject(ab) then
    return
  end
  local now = UEBridge.now_sec()
  local is_threatening = detect_aim_is_threatening(ab)
  local target_actor = resolve_target_actor(ab)
  local target_id = UEBridge.IsValidObject(target_actor) and UEBridge.GetFullNameSafe(target_actor) or nil
  if is_threatening then
    PatrolRules.record_aim_target(state, target_id, true, now)
    if mod_cfg.ConductPointsGuard.GuardSelfDefenseDriverVehicle then
      local driver_prop = UEBridge.SafeGetProperty(ab, "AimTargetDriver")
      local npv_prop = UEBridge.SafeGetProperty(ab, "InteractibleNpv")
      local npc_cand = UEBridge.IsValidObject(driver_prop) and driver_prop or target_actor
      local veh_cand = UEBridge.IsValidObject(npv_prop) and npv_prop or nil
      record_driver_vehicle_link(npc_cand, veh_cand, now)
    end
    return
  end

  local decision = PatrolRules.evaluate_cp_guard(state, {
    is_host = true,
    event_kind = "aim_pedestrian_cross",
    target_id = target_id,
  }, now, mod_cfg.ConductPointsGuard)

  -- Record non-threatening aim samples as well so history accurately reflects aim transitions.
  PatrolRules.record_aim_target(state, target_id, false, now)

  if decision.should_protect then
    arm_cp_refund_window(decision.reason, 2.5)
    if mod_cfg.ConductPointsGuard.LogSuppressedPenalties then
      ModLog.Info("ConductPointsGuard armed pedestrian cross-fire protection during active threat aim.")
    end
  end
end

-- ARR-04 / ARR-05: Protect handcuffing for illegal drug possession after legal search (Heroin + other drugs).
on_handcuff_heroin = function(self_ctx)
  if not mod_cfg or not mod_cfg.ConductPointsGuard.Enabled or not mod_cfg.ConductPointsGuard.GuardLegalSearchDrugs then
    return
  end
  if not UEBridge.CanRunModule("HostAuthoritative", mod_cfg) then
    return
  end
  local ab = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(ab) then
    return
  end
  local now = UEBridge.now_sec()
  local npc_id = resolve_target_id(ab)
  local ab_name = UEBridge.GetFullNameSafe(ab)
  if ab_name:find("PossessionHeroin", 1, true) then
    PatrolRules.record_heroin_possession_charge(state, npc_id, now)
  end
  local found_ev = UEBridge.SafeGetProperty(ab, "FoundEvidence")
  local decision = PatrolRules.evaluate_cp_guard(state, {
    is_host = true,
    event_kind = "handcuff_illegal_drugs",
    npc_id = npc_id,
    has_drug_evidence = has_illegal_drug_evidence(found_ev),
  }, now, mod_cfg.ConductPointsGuard)
  if decision.should_protect then
    arm_cp_refund_window(decision.reason, 4.0)
    if mod_cfg.ConductPointsGuard.LogSuppressedPenalties then
      ModLog.Info("ConductPointsGuard armed ARR-04 legal-search drug possession protection (" .. tostring(npc_id) .. ").")
    end
  end
end

-- ARR-05b: Protect handcuffing for Fentanyl possession (-10 CP bug: GA_Handcuff_PossessionFentanyl lacks RequiredEvidence).
local function on_handcuff_fentanyl(self_ctx)
  if not mod_cfg or not mod_cfg.ConductPointsGuard.Enabled or not mod_cfg.ConductPointsGuard.GuardLegalSearchDrugs then
    return
  end
  if not UEBridge.CanRunModule("HostAuthoritative", mod_cfg) then
    return
  end
  local ab = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(ab) then
    return
  end
  local now = UEBridge.now_sec()
  local npc_id = resolve_target_id(ab)
  local found_ev = UEBridge.SafeGetProperty(ab, "FoundEvidence")
  local decision = PatrolRules.evaluate_cp_guard(state, {
    is_host = true,
    event_kind = "handcuff_fentanyl_possession",
    npc_id = npc_id,
    has_drug_evidence = has_illegal_drug_evidence(found_ev),
    was_legally_searched = (npc_id ~= nil and state.frisked_drug_npcs and state.frisked_drug_npcs[npc_id] ~= nil) or (npc_id ~= nil and state.frisked_weapon_npcs and state.frisked_weapon_npcs[npc_id] ~= nil),
  }, now, mod_cfg.ConductPointsGuard)
  if decision.should_protect then
    arm_cp_refund_window(decision.reason, 4.0)
    if mod_cfg.ConductPointsGuard.LogSuppressedPenalties then
      ModLog.Info("ConductPointsGuard armed ARR-05b Fentanyl possession CP protection (" .. tostring(npc_id) .. ").")
    end
  end
end

-- ARR-05: Guard against Possession of Heroin accidentally triggering DUI Heroin (-7 CP) simultaneously.
local function on_handcuff_dui_heroin(self_ctx)
  if not mod_cfg or not mod_cfg.ConductPointsGuard.Enabled or not mod_cfg.ConductPointsGuard.GuardHeroinDuiOverlap then
    return
  end
  if not UEBridge.CanRunModule("HostAuthoritative", mod_cfg) then
    return
  end
  local ab = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(ab) then
    return
  end
  local npc_id = resolve_target_id(ab)
  local decision = PatrolRules.evaluate_cp_guard(state, {
    is_host = true,
    event_kind = "handcuff_dui_heroin_overlap",
    npc_id = npc_id,
  }, UEBridge.now_sec(), mod_cfg.ConductPointsGuard)
  if decision.should_protect then
    arm_cp_refund_window(decision.reason, 4.0)
    if mod_cfg.ConductPointsGuard.LogSuppressedPenalties then
      ModLog.Info("ConductPointsGuard armed ARR-05 Heroin+DUI overlap protection (" .. tostring(npc_id) .. ").")
    end
  end
end

-- CP-02: Protect handcuffing for open warrant (Ability.Handcuffing.OpenWarant official game tag typo).
on_handcuff_open_warrant = function(self_ctx)
  if not mod_cfg or not mod_cfg.ConductPointsGuard.Enabled or not mod_cfg.ConductPointsGuard.GuardWarrantAndStolenId then
    return
  end
  if not UEBridge.CanRunModule("HostAuthoritative", mod_cfg) then
    return
  end
  local ab = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(ab) then
    return
  end
  local npc_id = resolve_target_id(ab)
  local decision = PatrolRules.evaluate_cp_guard(state, {
    is_host = true,
    event_kind = "handcuff_open_warrant",
    npc_id = npc_id,
  }, UEBridge.now_sec(), mod_cfg.ConductPointsGuard)
  if decision.should_protect then
    arm_cp_refund_window(decision.reason, 4.0)
    if mod_cfg.ConductPointsGuard.LogSuppressedPenalties then
      ModLog.Info("ConductPointsGuard armed CP-02 open warrant protection (" .. tostring(npc_id) .. ").")
    end
  end
end

-- CP-04: Protect handcuffing for stolen ID when bIsUsingStolenId == true.
on_handcuff_stolen_id = function(self_ctx)
  if not mod_cfg or not mod_cfg.ConductPointsGuard.Enabled or not mod_cfg.ConductPointsGuard.GuardWarrantAndStolenId then
    return
  end
  if not UEBridge.CanRunModule("HostAuthoritative", mod_cfg) then
    return
  end
  local ab = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(ab) then
    return
  end
  local npc = resolve_target_actor(ab)
  local npc_id = UEBridge.IsValidObject(npc) and UEBridge.GetFullNameSafe(npc) or nil
  local npc_stolen, ok_ns = UEBridge.SafeGetProperty(npc, "bIsUsingStolenId")
  local ab_stolen, ok_as = UEBridge.SafeGetProperty(ab, "bIsUsingStolenId")
  local is_using_stolen_id = (ok_ns and npc_stolen == true) or (ok_as and ab_stolen == true)

  local decision = PatrolRules.evaluate_cp_guard(state, {
    is_host = true,
    event_kind = "handcuff_stolen_id",
    npc_id = npc_id,
    is_using_stolen_id = is_using_stolen_id,
  }, UEBridge.now_sec(), mod_cfg.ConductPointsGuard)
  if decision.should_protect then
    arm_cp_refund_window(decision.reason, 4.0)
    if mod_cfg.ConductPointsGuard.LogSuppressedPenalties then
      ModLog.Info("ConductPointsGuard armed CP-04 stolen ID protection (" .. tostring(npc_id) .. ").")
    end
  end
end

-- CP-03: Protect DUI alcohol/drug tests on drivers (including accident scenes).
local function on_dui_test_activate(self_ctx)
  if not mod_cfg or not mod_cfg.ConductPointsGuard.Enabled or not mod_cfg.ConductPointsGuard.GuardAccidentDuiAndStolenCar then
    return
  end
  if not UEBridge.CanRunModule("HostAuthoritative", mod_cfg) then
    return
  end
  local ab = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(ab) then
    return
  end
  local npc_id = resolve_target_id(ab)
  local decision = PatrolRules.evaluate_cp_guard(state, {
    is_host = true,
    event_kind = "accident_dui_test",
    npc_id = npc_id,
  }, UEBridge.now_sec(), mod_cfg.ConductPointsGuard)
  if decision.should_protect then
    arm_cp_refund_window(decision.reason, 4.0)
    if mod_cfg.ConductPointsGuard.LogSuppressedPenalties then
      ModLog.Info("ConductPointsGuard armed CP-03 accident/driver DUI test protection (" .. tostring(npc_id) .. ").")
    end
  end
end

-- CP-05: Protect handcuffing for stolen car when bIsReportedStolen == true.
on_handcuff_stolen_car = function(self_ctx)
  if not mod_cfg or not mod_cfg.ConductPointsGuard.Enabled or not mod_cfg.ConductPointsGuard.GuardAccidentDuiAndStolenCar then
    return
  end
  if not UEBridge.CanRunModule("HostAuthoritative", mod_cfg) then
    return
  end
  local ab = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(ab) then
    return
  end
  local npc = resolve_target_actor(ab)
  local npc_id = UEBridge.IsValidObject(npc) and UEBridge.GetFullNameSafe(npc) or nil
  local veh = UEBridge.SafeGetProperty(ab, "InteractibleNpv")
  if not UEBridge.IsValidObject(veh) and UEBridge.IsValidObject(npc) then
    local ok_v, drv_veh = UEBridge.SafeInvoke(npc, "GetDrivingVehicle")
    if ok_v and UEBridge.IsValidObject(drv_veh) then
      veh = drv_veh
    end
  end
  local ab_stolen, ok_as = UEBridge.SafeGetProperty(ab, "bIsReportedStolen")
  local veh_stolen, ok_vs = UEBridge.SafeGetProperty(veh, "bIsReportedStolen")
  local is_reported_stolen = (ok_as and ab_stolen == true) or (ok_vs and veh_stolen == true)

  local decision = PatrolRules.evaluate_cp_guard(state, {
    is_host = true,
    event_kind = "handcuff_stolen_car",
    npc_id = npc_id,
    is_reported_stolen = is_reported_stolen,
  }, UEBridge.now_sec(), mod_cfg.ConductPointsGuard)
  if decision.should_protect then
    arm_cp_refund_window(decision.reason, 4.0)
    if mod_cfg.ConductPointsGuard.LogSuppressedPenalties then
      ModLog.Info("ConductPointsGuard armed CP-05 stolen car protection (" .. tostring(npc_id) .. ").")
    end
  end
end

-- CP-06: Protect against -20 CP penalty when a fleeing suspect surrenders at the exact millisecond the taser fires.
local function on_taser_shoot_activate(self_ctx)
  if not mod_cfg or not mod_cfg.ConductPointsGuard.Enabled or not mod_cfg.ConductPointsGuard.GuardTaserLastSecondSurrender then
    return
  end
  if not UEBridge.CanRunModule("HostAuthoritative", mod_cfg) then
    return
  end
  local ab = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(ab) then
    return
  end
  local was_fleeing_or_fighting = false
  local ok_f, is_fighting = UEBridge.SafeInvoke(ab, "IsFightingCriminal")
  if ok_f and is_fighting == true then
    was_fleeing_or_fighting = true
  end
  local decision = PatrolRules.evaluate_cp_guard(state, {
    is_host = true,
    event_kind = "taser_last_second_surrender",
    was_fleeing_or_fighting = was_fleeing_or_fighting,
  }, UEBridge.now_sec(), mod_cfg.ConductPointsGuard)
  if decision.should_protect then
    arm_cp_refund_window(decision.reason, 3.0)
    if mod_cfg.ConductPointsGuard.LogSuppressedPenalties then
      ModLog.Info("ConductPointsGuard armed CP-06 taser last-second surrender protection (reason=" .. tostring(decision.reason) .. ").")
    end
  end
end

-- Absolute CP update handler (WBP_Score:OnConductPointsChanged_Event / ShiftSystemComponent:OnRep_ConductPoints).
local function handle_absolute_cp_value(current_cp)
  if is_restoring_cp or type(current_cp) ~= "number" then
    return
  end
  local previous_cp = last_known_cp
  -- Update last_known_cp BEFORE any restoration call to protect against re-entrant callbacks.
  last_known_cp = current_cp

  local now = UEBridge.now_sec()
  if type(previous_cp) == "number" and current_cp < previous_cp then
    if mod_cfg and mod_cfg.ConductPointsGuard.NoConductPointLoss == true then
      try_restore_conduct_points(previous_cp, previous_cp - current_cp, "sandbox_no_conduct_point_loss")
      return
    end
    if now <= pending_refund_until then
      local loss = previous_cp - current_cp
      local reason = pending_refund_reason
      pending_refund_until = 0
      pending_refund_reason = nil
      try_restore_conduct_points(previous_cp, loss, reason)
    end
  end
end

-- Delta CP update handler (ShiftSystemComponent:OnConductPointsChanged when passing a signed delta).
local function handle_delta_cp_value(delta_cp)
  if is_restoring_cp or type(delta_cp) ~= "number" then
    return
  end
  local current_cp = read_current_conduct_points(nil)
  if type(current_cp) == "number" then
    handle_absolute_cp_value(current_cp)
    return
  end
  if delta_cp < 0 and type(last_known_cp) == "number" then
    local previous_cp = last_known_cp
    local updated_cp = previous_cp + delta_cp
    last_known_cp = updated_cp
    local now = UEBridge.now_sec()
    if now <= pending_refund_until then
      local reason = pending_refund_reason
      pending_refund_until = 0
      pending_refund_reason = nil
      try_restore_conduct_points(previous_cp, -delta_cp, reason)
    end
  end
end

local function on_score_conduct_points_changed(self_ctx, new_cp_param)
  if not mod_cfg or not mod_cfg.ConductPointsGuard.Enabled then
    return
  end
  if not UEBridge.CanRunModule("HostAuthoritative", mod_cfg) then
    return
  end
  local current_cp = nil
  if new_cp_param ~= nil then
    local ok_p, val = pcall(function()
      return new_cp_param:get()
    end)
    if ok_p and type(val) == "number" then
      current_cp = val
    end
  end
  if current_cp == nil then
    local widget = self_ctx and self_ctx:get() or nil
    if UEBridge.IsValidObject(widget) then
      local ok_g, val = UEBridge.SafeInvoke(widget, "GetConductPoints")
      if ok_g and type(val) == "number" then
        current_cp = val
      end
    end
  end
  handle_absolute_cp_value(current_cp)
end

local function on_shift_comp_rep_cp(self_ctx)
  if not mod_cfg or not mod_cfg.ConductPointsGuard.Enabled then
    return
  end
  if not UEBridge.CanRunModule("HostAuthoritative", mod_cfg) then
    return
  end
  local comp = self_ctx and self_ctx:get() or nil
  local current_cp = read_current_conduct_points(comp)
  handle_absolute_cp_value(current_cp)
end

local function on_shift_comp_cp_changed(self_ctx, param1)
  if not mod_cfg or not mod_cfg.ConductPointsGuard.Enabled then
    return
  end
  if not UEBridge.CanRunModule("HostAuthoritative", mod_cfg) then
    return
  end
  local comp = self_ctx and self_ctx:get() or nil
  local current_cp = read_current_conduct_points(comp)
  if type(current_cp) == "number" then
    handle_absolute_cp_value(current_cp)
    return
  end
  if param1 ~= nil then
    local ok_d, delta = pcall(function()
      return param1:get()
    end)
    if ok_d and type(delta) == "number" then
      handle_delta_cp_value(delta)
    end
  end
end

function ConductPointsGuard.init(cfg)
  mod_cfg = cfg
  state = PatrolRules.create_cp_guard_state()
  last_known_cp = nil
  pending_refund_until = 0
  pending_refund_reason = nil
  is_restoring_cp = false

  if not cfg.ConductPointsGuard.Enabled then
    ModLog.Debug("ConductPointsGuard disabled in config.ini.")
    return
  end

  -- Initialize CP baseline on shift entry so the first CP deduction of a shift is detected.
  UEBridge.SafeRegisterHook("ARR01.ShiftStartedInitCP", SHIFT_STARTED_HOOKS, nil, function()
    initialize_shift_cp_baseline()
  end)

  -- Post-Hooks for frisk/search so FoundEvidence is populated before inspection.
  UEBridge.SafeRegisterHook("ARR01.FriskNpc", FRISK_SEARCH_HOOKS, nil, on_frisk_or_search_post)
  UEBridge.SafeRegisterHook("ARR01.FriskNpcEnd", FRISK_END_HOOKS, on_frisk_or_search_post)
  UEBridge.SafeRegisterHook("ARR01.SearchNpc", SEARCH_NPC_HOOKS, nil, on_frisk_or_search_post)
  UEBridge.SafeRegisterHook("ARR01.SearchNpcBaseEnd", SEARCH_NPC_BASE_END_HOOKS, on_frisk_or_search_post)

  UEBridge.SafeRegisterHook("ARR01.HandcuffJust", HANDCUFF_JUST_HOOKS, on_handcuff)
  UEBridge.SafeRegisterHook("ARR01.HandcuffActivate", HANDCUFF_ACTIVATE_HOOKS, on_handcuff)

  -- Distinct hook_ids for v0.3.0..v0.4.7 advanced CP exemptions (ARR-04/05/05b, CP-02..05).
  UEBridge.SafeRegisterHook("ARR04.HandcuffHeroin", HANDCUFF_HEROIN_HOOKS, on_handcuff_heroin)
  UEBridge.SafeRegisterHook("ARR05b.HandcuffFentanyl", HANDCUFF_FENTANYL_HOOKS, on_handcuff_fentanyl)
  UEBridge.SafeRegisterHook("ARR05.HandcuffDuiHeroin", HANDCUFF_DUI_HEROIN_HOOKS, on_handcuff_dui_heroin)
  for _, drug_hook in ipairs(EXTRA_DRUG_HANDCUFF_HOOKS) do
    UEBridge.SafeRegisterHook(drug_hook.id, drug_hook.paths, on_handcuff_heroin)
  end
  UEBridge.SafeRegisterHook("CP02.HandcuffWarrant", HANDCUFF_WARRANT_HOOKS, on_handcuff_open_warrant)
  UEBridge.SafeRegisterHook("CP04.HandcuffStolenId", HANDCUFF_STOLEN_ID_HOOKS, on_handcuff_stolen_id)
  UEBridge.SafeRegisterHook("CP03.DuiAlcohol", DUI_ALCOHOL_HOOKS, on_dui_test_activate)
  UEBridge.SafeRegisterHook("CP03.DuiDrug", DUI_DRUG_HOOKS, on_dui_test_activate)
  UEBridge.SafeRegisterHook("CP05.HandcuffStolenCar", HANDCUFF_STOLEN_CAR_HOOKS, on_handcuff_stolen_car)

  UEBridge.SafeRegisterHook("ARR01.ReleaseBaseActivate", RELEASE_ACTIVATE_HOOKS, on_release)
  UEBridge.SafeRegisterHook("ARR01.ReleaseBaseEnd", RELEASE_END_HOOKS, on_release)

  -- Distinct hook_ids for all tow call variants.
  UEBridge.SafeRegisterHook("ARR01.TowBase", TOW_BASE_HOOKS, on_tow_after_release)
  UEBridge.SafeRegisterHook("ARR01.TowCrashedCar", TOW_CRASHED_HOOKS, on_tow_after_release)
  UEBridge.SafeRegisterHook("ARR01.TowStandingCar", TOW_STANDING_CAR_HOOKS, on_tow_after_release)
  UEBridge.SafeRegisterHook("ARR01.TowStandingTruck", TOW_STANDING_TRUCK_HOOKS, on_tow_after_release)

  -- Distinct hook_ids for gun vs ranged/taser aiming and taser firing classes.
  UEBridge.SafeRegisterHook("ARR01.AimGunTargetChanged", AIM_GUN_TARGET_HOOKS, on_aim_target_changed)
  UEBridge.SafeRegisterHook("ARR01.AimRangedStart", AIM_RANGED_START_HOOKS, on_aim_target_changed)
  UEBridge.SafeRegisterHook("CP06.TaserShoot", TASER_SHOOT_HOOKS, on_taser_shoot_activate)

  -- Separate absolute vs component replication/changed CP callbacks.
  UEBridge.SafeRegisterHook("ARR01.ScoreConductPointsChanged", SCORE_CP_ABSOLUTE_HOOKS, on_score_conduct_points_changed)
  UEBridge.SafeRegisterHook("ARR01.ShiftCompRepCP", SHIFT_COMP_REP_CP_HOOKS, nil, on_shift_comp_rep_cp)
  UEBridge.SafeRegisterHook("ARR01.ShiftCompOnCPChanged", SHIFT_COMP_CHANGED_HOOKS, nil, on_shift_comp_cp_changed)
end

return ConductPointsGuard
