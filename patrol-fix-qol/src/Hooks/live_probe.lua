-- Live diagnostic probe for author playtest ([Debug] DumpLiveTargets = true).
-- Inspects live Boston classes, properties, and attached hook states once per patrol world
-- (skipping MainMenu/Entry) and writes concise [Probe] lines to UE4SS.log.
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")

local LiveProbe = {}

local mod_cfg = nil
local last_probed_world = nil

local CLIENT_RESTART_HOOKS = {
  "/Script/Engine.PlayerController:ClientRestart",
}

local TARGET_SPECS = {
  {
    label = "BP_GameState_C",
    class_name = "BP_GameState_C",
    props = { "GameFlowService", "bWasActiveShiftResumed", "ActiveShiftData", "bEndingShiftLate", "ReturnToPrecinctStateObj", "ShiftSelectionStateObj", "DebriefStateObj", "CityAreaGameServiceComponent", "CalloutSystemStateComponent" },
  },
  {
    label = "ShiftSystemComponent",
    class_name = "ShiftSystemComponent",
    props = { "ConductPoints", "ConductPointDeductionMode", "ActiveShiftData" },
  },
  {
    label = "BP_PlayerController_C",
    class_name = "BP_PlayerController_C",
    props = { "InputModeManagerComponent", "DefaultInputMode", "DefinedInputMode", "bShowMouseCursor", "MenuControllerComponent", "PlayerFlightPreventionComponent" },
  },
  {
    label = "BP_PlayerCharacter_C",
    class_name = "BP_PlayerCharacter_C",
    props = { "CharacterMovement", "InteractionWheelComponent", "PsAbilitySystemComponent", "bIsEscorting" },
  },
  {
    label = "GA_GreetNpc_C",
    class_name = "GA_GreetNpc_C",
    props = { "bWasCancelled", "bWasResponded", "ShouldUnequipTools", "NpcToGreet" },
  },
  {
    label = "GA_SearchNpv_Base_C",
    class_name = "GA_SearchNpv_Base_C",
    props = { "NearestInventorySlotName", "InventorySlotDataComponent", "NpvInventoryComponent", "JustificationStatus", "InteractibleNpv" },
  },
  {
    label = "GA_SearchNpv_C",
    class_name = "GA_SearchNpv_C",
    props = { "bFoundIllegalItem", "InventorySlot" },
  },
  {
    label = "GA_SearchTruck_C",
    class_name = "GA_SearchTruck_C",
    props = { "bFoundIllegalItem", "InventoryName" },
  },
  {
    label = "GA_SitDownToWriteShiftEndReport_C",
    class_name = "GA_SitDownToWriteShiftEndReport_C",
    props = { "EndedShift", "PrecinctTerminal", "ShiftInfo" },
  },
  {
    label = "GA_InteractPrecinctTerminal_C",
    class_name = "GA_InteractPrecinctTerminal_C",
    props = { "TargetActor" },
  },
  {
    label = "WBP_WaitingForPlayerToEndShift_C",
    class_name = "WBP_WaitingForPlayerToEndShift_C",
    props = { "bWantsToEndShift", "bWasActiveShiftResumed", "RemainingSeconds" },
  },
  {
    label = "GC_PlayerInBufferRadius_C",
    class_name = "GC_PlayerInBufferRadius_C",
    props = { "BufferRadiusCm", "IsLeavingAsssignedArea", "bEnabled", "bWantsToShowInUI", "TargetPostWeight" },
  },
  {
    label = "BP_TowTruck_C",
    class_name = "BP_TowTruck_C",
    props = { "NpvDropOffPoint", "TowedVehicleSnapDistanceSquared" },
  },
  {
    label = "BP_ArrestTransport_C",
    class_name = "BP_ArrestTransport_C",
    props = { "SirenComponent", "bSirenIsOn" },
  },
  {
    label = "BP_Ambulance_C",
    class_name = "BP_Ambulance_C",
    props = { "SirenComponent", "bSirenIsOn" },
  },
  {
    label = "BP_ServiceVehicleBlockedSafeguardRule_C",
    class_name = "BP_ServiceVehicleBlockedSafeguardRule_C",
    props = {},
  },
  {
    label = "WBP_Score_C",
    class_name = "WBP_Score_C",
    props = { "bCanUpdateScores", "bWasActiveShiftResumed" },
  },
  {
    label = "WBP_Intuition_C",
    class_name = "WBP_Intuition_C",
    props = { "ConductPoints", "ConductPointLoss" },
  },
  {
    label = "WBP_EncounterNotification_C",
    class_name = "WBP_EncounterNotification_C",
    props = { "EncounterIntuitions", "CachedEncounterReports", "ConductPoints" },
  },
  {
    label = "GA_FriskNpc_C",
    class_name = "GA_FriskNpc_C",
    props = { "FoundEvidence" },
  },
  {
    label = "GA_Handcuff_C",
    class_name = "GA_Handcuff_C",
    props = { "JustificationStatus", "InteractibleActor" },
  },
  {
    label = "GA_ReleaseBase_C",
    class_name = "GA_ReleaseBase_C",
    props = { "Justification", "InteractibleActor" },
  },
  {
    label = "GA_CallTow_Base_C",
    class_name = "GA_CallTow_Base_C",
    props = { "bCanCallOfficerTowIfTruckFailed", "bForceOfficerTow", "InteractibleActor" },
  },
  {
    label = "GA_CallTowTruckOnCrashedCar_C",
    class_name = "GA_CallTowTruckOnCrashedCar_C",
    props = { "JustificationStatus", "InteractibleActor" },
  },
  {
    label = "GA_Tool_Gun_Aiming_C",
    class_name = "GA_Tool_Gun_Aiming_C",
    props = { "bIsAimingAtThreateningNpc", "AimDangerRadius", "AimTargetNpc" },
  },
  {
    label = "GA_RangedWeapon_Aiming_C",
    class_name = "GA_RangedWeapon_Aiming_C",
    props = { "AimTarget", "AimTargetNpc", "AimTargetDriver", "JustificationStatus" },
  },
  {
    label = "GA_Sprint_C",
    class_name = "GA_Sprint_C",
    props = { "bToggleSprint", "bWasCancelled" },
  },
  {
    label = "GA_EscortNpc_C",
    class_name = "GA_EscortNpc_C",
    props = { "EscortedNpc" },
  },
  {
    label = "GA_Detain_C",
    class_name = "GA_Detain_C",
    props = { "InteractibleActor", "JustificationStatus" },
  },
  {
    label = "BP_HumanoidNpcActor_C",
    class_name = "BP_HumanoidNpcActor_C",
    props = { "NpcFleeingComponent", "NpcEscortMovementComponent", "ActionsComp" },
  },
  {
    label = "PsGameFlowService",
    class_name = "PsGameFlowService",
    props = { "CurrentState", "ServerStateHistory" },
  },
  {
    label = "CityAreaGameServiceComponent",
    class_name = "CityAreaGameServiceComponent",
    props = { "AssignedArea" },
  },
  {
    label = "InputModeManagerComponent",
    class_name = "InputModeManagerComponent",
    props = { "LastAppliedInputMode" },
  },
  {
    label = "NpvInventorySlotDataComponent",
    class_name = "NpvInventorySlotDataComponent",
    props = { "InspectionSpots", "InventorySlots" },
  },
  {
    label = "BP_AutoOpenDoor_Precinct_C",
    class_name = "BP_AutoOpenDoor_Precinct_C",
    props = { "WaitForLevels", "LevelStreamingTrigger", "bIsOpening", "bIsDoorOpen", "AutoCloseDelay" },
  },
  {
    label = "GA_VehicleControlOperationQuickRepair_C",
    class_name = "GA_VehicleControlOperationQuickRepair_C",
    props = { "Garage", "bLockedInteraction", "bIsEnteringOrExitingGarage", "DrivingLock", "ObjectLock" },
  },
  {
    label = "GA_OpenPauseMenu_C",
    class_name = "GA_OpenPauseMenu_C",
    props = {},
  },
  {
    label = "GA_Handcuff_PossessionHeroin_C",
    class_name = "GA_Handcuff_PossessionHeroin_C",
    props = { "RequiredEvidence" },
  },
  {
    label = "GA_Handcuff_OpenWarrant_C",
    class_name = "GA_Handcuff_OpenWarrant_C",
    props = { "RequiredEvidence" },
  },
  {
    label = "GA_Handcuff_StolenID_C",
    class_name = "GA_Handcuff_StolenID_C",
    props = { "RequiredEvidence" },
  },
  {
    label = "GA_Handcuff_StolenCar_C",
    class_name = "GA_Handcuff_StolenCar_C",
    props = { "RequiredEvidence", "bDoesJustificationDifferInBorderCallout" },
  },
  {
    label = "GA_InteractionCarTuggingEnable_C",
    class_name = "GA_InteractionCarTuggingEnable_C",
    props = { "BalancingData" },
  },
  {
    label = "CarTuggingBalancingData",
    class_name = "CarTuggingBalancingData",
    props = { "MaxDistanceTuggingCar" },
  },
  {
    label = "BP_AccidentSite_C",
    class_name = "BP_AccidentSite_C",
    props = { "AccidentAreaSpaceComponent" },
  },
  {
    label = "GA_GiveAccidentReport_C",
    class_name = "GA_GiveAccidentReport_C",
    props = { "bWasCancelled", "InteractibleActor" },
  },
  {
    label = "CalloutSystemComponent",
    class_name = "CalloutSystemComponent",
    props = { "CurrentlyProposedEncounterCallout", "CurrentlyActiveEncounterCallout" },
  },
  {
    label = "GA_CallArrestBackup_C",
    class_name = "GA_CallArrestBackup_C",
    props = { "InteractibleActor" },
  },
  {
    label = "GA_CallAmbulance_C",
    class_name = "GA_CallAmbulance_C",
    props = { "InteractibleActor" },
  },
  {
    label = "WBP_ShiftSelectionPopup_C",
    class_name = "WBP_ShiftSelectionPopup_C",
    props = { "CarPatrolDurationIdx", "FootPatrolDurationIdx", "WBP_ShiftDurationSelector" },
  },
  {
    label = "WBP_ShiftDurationSelect_C",
    class_name = "WBP_ShiftDurationSelect_C",
    props = { "CurrentIndex", "MaxIndex", "Durations" },
  },
  {
    label = "BP_Precinct_C",
    class_name = "BP_Precinct_C",
    props = { "AutoOpenDoorTriggers" },
  },
  {
    label = "GA_DUI_AlcoholTest_C",
    class_name = "GA_DUI_AlcoholTest_C",
    props = { "bIsTestPositive", "BloodAlcoholLevel" },
  },
  {
    label = "GA_DUI_DrugTest_C",
    class_name = "GA_DUI_DrugTest_C",
    props = { "bIsTestPositive", "DrugState" },
  },
  {
    label = "BP_PatrolVehicleALPRComponent_C",
    class_name = "BP_PatrolVehicleALPRComponent_C",
    props = { "GuiRequest", "bAlwaysShowUI" },
  },
  {
    label = "WBP_ALPR_C",
    class_name = "WBP_ALPR_C",
    props = { "LicensePlateDataQ1", "LicensePlateDataQ2" },
  },
  {
    label = "EncounterEntityHistoryComponent",
    class_name = "EncounterEntityHistoryComponent",
    props = { "FastReplicatedEncounterHistoryEntryArray" },
  },
  {
    label = "WBP_BackgroundCheck_App_C",
    class_name = "WBP_BackgroundCheck_App_C",
    props = { "bIsWidgetActive" },
  },
  {
    label = "BP_ExtinguishableFire_C",
    class_name = "BP_ExtinguishableFire_C",
    props = { "HP", "CarBurningFire", "CarExtinguishedSmoke", "Flicker" },
  },
  {
    label = "BP_RagdollComponent_C",
    class_name = "BP_RagdollComponent_C",
    props = { "bIsRagdolling" },
  },
  {
    label = "BP_InspectionBooth_C",
    class_name = "BP_InspectionBooth_C",
    props = { "bIsDoorOpen" },
  },
  {
    label = "BP_BoomBarrier_C",
    class_name = "BP_BoomBarrier_C",
    props = { "bIsOpen", "bIsBoomDestroyed", "bLocalIsBoomDestroyed" },
  },
  {
    label = "WBP_AppDevInfo_C",
    class_name = "WBP_AppDevInfo_C",
    props = { "BetaLabelRoot", "BetaLabelText", "DevBuildInfo", "VersionNumberText" },
  },
  {
    label = "WBP_ProjectVersionText_C",
    class_name = "WBP_ProjectVersionText_C",
    props = { "TextBlock" },
  },
  {
    label = "LoadingScreenSubsystem",
    class_name = "LoadingScreenSubsystem",
    props = {},
  },
  {
    label = "WBP_AsyncWaitPopup_C",
    class_name = "WBP_AsyncWaitPopup_C",
    props = { "bIsWidgetActive" },
  },
  {
    label = "WBP_LoadingSpinner_C",
    class_name = "WBP_LoadingSpinner_C",
    props = {},
  },
  {
    label = "BP_DialogueManager_C",
    class_name = "BP_DialogueManager_C",
    props = { "MinDialogueLineDuration", "PauseBetweenDialogueLines", "DialoguePlaybackComponent" },
  },
  {
    label = "WBP_InteractionPrompt_SkipDialogueLine_C",
    class_name = "WBP_InteractionPrompt_SkipDialogueLine_C",
    props = { "bPlayerCanSkipLine", "CurrentPlayingDialogueStateHandle" },
  },
  {
    label = "WBP_ShiftEndReport_C",
    class_name = "WBP_ShiftEndReport_C",
    props = { "bIsWidgetActive" },
  },
  {
    label = "WBP_Minimap_ThirdPerson_C",
    class_name = "WBP_Minimap_ThirdPerson_C",
    props = { "bIsWidgetActive", "WBP_Minimap_Base" },
  },
  {
    label = "WBP_Speedometer_C",
    class_name = "WBP_Speedometer_C",
    props = {},
  },
  {
    label = "FastEnterExitVehicleBalancingData",
    class_name = "FastEnterExitVehicleBalancingData",
    props = { "FastEnterVehiclePlayRate", "FastExitVehiclePlayRate" },
  },
  {
    label = "BP_FirstPersonCarCameraControlComponent_C",
    class_name = "BP_FirstPersonCarCameraControlComponent_C",
    props = { "bEnableAutomaticRecenter" },
  },
  {
    label = "EncounterReportComponent",
    class_name = "EncounterReportComponent",
    props = {},
  },
  {
    label = "EncounterCategoryData",
    class_name = "EncounterCategoryData",
    props = {},
  },
}

local function format_prop_value(val)
  if val == nil then
    return "nil"
  end
  if type(val) ~= "userdata" then
    return tostring(val)
  end
  local ok_str, str_val = pcall(function()
    if val.ToString ~= nil then
      return val:ToString()
    end
    return nil
  end)
  if ok_str and type(str_val) == "string" then
    return '"' .. str_val .. '"'
  end
  local ok_arr, arr_num = pcall(function()
    if val.GetArrayNum ~= nil then
      return val:GetArrayNum()
    end
    return nil
  end)
  if ok_arr and type(arr_num) == "number" then
    return string.format("TArray[%d]", arr_num)
  end
  return UEBridge.IsValidObject(val) and "valid" or "null_uobj"
end

local function summarize_object_props(obj, props)
  local items = {}
  for _, prop_name in ipairs(props) do
    local val, ok = UEBridge.SafeGetProperty(obj, prop_name)
    if not ok then
      items[#items + 1] = prop_name .. "=MISSING"
    else
      items[#items + 1] = prop_name .. "=" .. format_prop_value(val)
    end
  end
  return (#items > 0) and table.concat(items, ", ") or "ok"
end

local function is_menu_or_entry_world(world_name)
  if type(world_name) ~= "string" or world_name == "" or world_name == "<unknown>" or world_name == "<invalid>" then
    return true
  end
  local lower = string.lower(world_name)
  return lower:find("mainmenu", 1, true) ~= nil
    or lower:find("entry", 1, true) ~= nil
    or lower:find("frontend", 1, true) ~= nil
    or lower:find("splash", 1, true) ~= nil
end

local function get_world_full_name(pc)
  local target_pc = UEBridge.IsValidObject(pc) and pc or UEBridge.GetLocalPlayerController()
  if not UEBridge.IsValidObject(target_pc) then
    return ""
  end
  local ok_w, world = UEBridge.SafeInvoke(target_pc, "GetWorld")
  if ok_w and UEBridge.IsValidObject(world) then
    return UEBridge.GetFullNameSafe(world)
  end
  return ""
end

function LiveProbe.run_dump(trigger_reason)
  if not mod_cfg or not mod_cfg.Debug.DumpLiveTargets then
    return
  end

  local role, has_auth, is_coop = UEBridge.GetNetworkAuthority()
  local world_name = get_world_full_name()
  ModLog.Info(string.format(
    "[Probe] === Live Target Dump (%s) | World=%s | Role=%s (hasAuth=%s, coop=%s) ===",
    tostring(trigger_reason or "auto"),
    (world_name ~= "" and world_name or "<unknown>"),
    role,
    tostring(has_auth),
    tostring(is_coop)
  ))

  local attached, pending = UEBridge.GetHookReport()
  ModLog.Info(string.format("[Probe] Hooks attached (%d): %s", #attached, (#attached > 0) and table.concat(attached, "; ") or "none"))
  if #pending > 0 then
    ModLog.Info(string.format("[Probe] Hooks still pending (%d): %s", #pending, table.concat(pending, ", ")))
  end

  for _, spec in ipairs(TARGET_SPECS) do
    local ok_find, obj = pcall(FindFirstOf, spec.class_name)
    if ok_find and UEBridge.IsValidObject(obj) then
      local prop_summary = summarize_object_props(obj, spec.props)
      ModLog.Info(string.format("[Probe] FOUND %-40s -> %s | %s", spec.label, UEBridge.GetFullNameSafe(obj), prop_summary))
    else
      local ok_cls, cls_obj = pcall(StaticFindObject, "/Script/Boston." .. spec.class_name)
      local status = (ok_cls and UEBridge.IsValidObject(cls_obj)) and "class_loaded_no_instance" or "not_loaded_yet"
      ModLog.Info(string.format("[Probe] MISS  %-40s -> %s", spec.label, status))
    end
  end

  ModLog.Info("[Probe] === End Live Target Dump ===")
end

local function schedule_world_probe(reason)
  if not mod_cfg or not mod_cfg.Debug.DumpLiveTargets then
    return
  end
  local delay_ms = math.max(0, math.floor((mod_cfg.Debug.ProbeDelaySec or 3.0) * 1000))
  UEBridge.SafeExecuteWithDelay(delay_ms, function()
    UEBridge.SafeCall("LiveProbe.Run", LiveProbe.run_dump, reason)
  end)
end

local function on_client_restart(self_ctx)
  local pc = self_ctx and self_ctx:get() or nil
  local world_name = get_world_full_name(pc)
  if is_menu_or_entry_world(world_name) then
    ModLog.Debug("LiveProbe skipped menu/entry world: " .. tostring(world_name))
    return
  end
  if world_name == last_probed_world then
    return
  end
  last_probed_world = world_name
  schedule_world_probe("patrol_world_entry")
end

function LiveProbe.init(cfg)
  mod_cfg = cfg
  last_probed_world = nil

  local dbg = cfg.Debug
  if not dbg.DumpLiveTargets then
    ModLog.Debug("LiveProbe disabled (DumpLiveTargets = false).")
    return
  end

  UEBridge.SafeRegisterHook("LiveProbe.ClientRestart", CLIENT_RESTART_HOOKS, on_client_restart)
end

return LiveProbe
