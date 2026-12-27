-- MP-03 (BackgroundCheck & ALPR Coop Sync), MP-02 (Vehicle Fire & Ragdoll/Taser Visual Resync),
-- and MP-07 (Coop shared points at any distance via DA_EncounterCategoryData + EncounterReportComponent).
-- Built strictly on verified symbols from Boston-Win64-Shipping.exe and extracted .uasset NameMaps.
-- Network scope: Hybrid (ClientSafe local resyncs + Peer/Host relevancy and encounter point sharing).
-- Zero FindAllOf scans, zero ReceiveTick hooks; bounded caches and integer ExecuteWithDelay timers.
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local CoopSyncFix = {}

local mod_cfg = nil
local state = PatrolRules.create_coop_sync_state()

local tracked_alpr_comps = {}
local tracked_alpr_count = 0
local tracked_alpr_widgets = {}
local tracked_alpr_widget_count = 0
local last_bg_app = nil
local recently_ragdolled_npcs = {}
local pending_ragdoll_resyncs = {}
local pending_ragdoll_count = 0
local encounter_distances_expanded = false
local saved_encounter_distances = {}
local cached_encounter_report_comp = nil

local MAX_TRACKED_COOP_OBJECTS = 32
local MAX_PENDING_RAGDOLL_RESYNCS = 8
local RECENT_RAGDOLL_WINDOW_SEC = 20.0

-- Verified asset & script class paths.
local ALPR_COMP_CLASS_PATH = "/Game/Core/Game/Vehicles/ALPR/BP_PatrolVehicleALPRComponent.BP_PatrolVehicleALPRComponent_C"
local ALPR_WIDGET_CLASS_PATH = "/Game/Core/Game/GUI/ALPR/WBP_ALPR.WBP_ALPR_C"
local FIRE_CLASS_PATH = "/Game/Art/Effects/BurningCar/BP_ExtinguishableFire.BP_ExtinguishableFire_C"

-- MP-03b: BackgroundCheck / PoliceComputer hooks.
local BG_OPEN_APP_HOOKS = {
  "/Game/Core/Game/GUI/Computer/BackgroundChecks/WBP_BackgroundCheck_App.WBP_BackgroundCheck_App_C:OpenApp",
  "Function /Game/Core/Game/GUI/Computer/BackgroundChecks/WBP_BackgroundCheck_App.WBP_BackgroundCheck_App_C:OpenApp",
  "/Script/Boston.ComputerAppWidget:OpenApp",
}

local PHONE_BG_HOOKS = {
  "/Game/Core/Game/Abilities/Tools/Phone/GA_Tool_Phone_BackgroundChecks.GA_Tool_Phone_BackgroundChecks_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Tools/Phone/GA_Tool_Phone_BackgroundChecks.GA_Tool_Phone_BackgroundChecks_C:K2_ActivateAbility",
}

local BOARD_COMP_DRIVER_HOOKS = {
  "/Game/Core/Game/Abilities/PatrolCar/BoardComputer/GA_VehicleControlOperation_BoardComputer.GA_VehicleControlOperation_BoardComputer_C:PerformVehicleControlOperation",
  "Function /Game/Core/Game/Abilities/PatrolCar/BoardComputer/GA_VehicleControlOperation_BoardComputer.GA_VehicleControlOperation_BoardComputer_C:PerformVehicleControlOperation",
  "/Game/Core/Game/Abilities/PatrolCar/BoardComputer/GA_VehicleControlOperation_BoardComputer.GA_VehicleControlOperation_BoardComputer_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/PatrolCar/BoardComputer/GA_VehicleControlOperation_BoardComputer.GA_VehicleControlOperation_BoardComputer_C:K2_ActivateAbility",
}

local BOARD_COMP_CODRIVER_HOOKS = {
  "/Game/Core/Game/Abilities/PatrolCar/BoardComputer/GA_CodriverOperation_BoardComputer.GA_CodriverOperation_BoardComputer_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/PatrolCar/BoardComputer/GA_CodriverOperation_BoardComputer.GA_CodriverOperation_BoardComputer_C:K2_ActivateAbility",
}

local HISTORY_ADD_NPC_HOOKS = {
  "/Script/Boston.EncounterEntityHistoryComponent:AddNpcToHistory",
  "Function /Script/Boston.EncounterEntityHistoryComponent:AddNpcToHistory",
}

local HISTORY_ADD_TRAFFIC_HOOKS = {
  "/Script/Boston.EncounterEntityHistoryComponent:AddTrafficVehicleToHistory",
  "Function /Script/Boston.EncounterEntityHistoryComponent:AddTrafficVehicleToHistory",
}

local HISTORY_ADD_PARKED_HOOKS = {
  "/Script/Boston.EncounterEntityHistoryComponent:AddParkedNpvToHistory",
  "Function /Script/Boston.EncounterEntityHistoryComponent:AddParkedNpvToHistory",
}

local HISTORY_UPDATE_REG_HOOKS = {
  "/Script/Boston.EncounterEntityHistoryComponent:UpdateEntriesWithVehicleRegistrationFlag",
  "Function /Script/Boston.EncounterEntityHistoryComponent:UpdateEntriesWithVehicleRegistrationFlag",
}

local HISTORY_UPDATE_VISA_HOOKS = {
  "/Script/Boston.EncounterEntityHistoryComponent:UpdateEntriesWithVisaFlag",
  "Function /Script/Boston.EncounterEntityHistoryComponent:UpdateEntriesWithVisaFlag",
}

local HISTORY_UPDATE_CRIME_HOOKS = {
  "/Script/Boston.EncounterEntityHistoryComponent:UpdateEntriesWithInternationalCrimeRecordFlag",
  "Function /Script/Boston.EncounterEntityHistoryComponent:UpdateEntriesWithInternationalCrimeRecordFlag",
}

-- MP-03a: ALPR seat & toggle hooks.
local CAR_DRIVER_ADDED_HOOKS = {
  "/Game/Core/Game/Vehicles/Drivable/Base/BP_PlayerPatrolCar.BP_PlayerPatrolCar_C:HandleDriverAdded",
  "Function /Game/Core/Game/Vehicles/Drivable/Base/BP_PlayerPatrolCar.BP_PlayerPatrolCar_C:HandleDriverAdded",
}

local CAR_CODRIVER_ADDED_HOOKS = {
  "/Game/Core/Game/Vehicles/Drivable/Base/BP_PlayerPatrolCar.BP_PlayerPatrolCar_C:HandleCodriverAdded",
  "Function /Game/Core/Game/Vehicles/Drivable/Base/BP_PlayerPatrolCar.BP_PlayerPatrolCar_C:HandleCodriverAdded",
}

local CAR_REP_DRIVER_HOOKS = {
  "/Script/Boston.PlayerPatrolVehicle:OnRep_Driver",
  "Function /Script/Boston.PlayerPatrolVehicle:OnRep_Driver",
  "/Game/Core/Game/Vehicles/Drivable/Base/BP_PlayerPatrolCar.BP_PlayerPatrolCar_C:OnRep_Driver",
}

local CAR_REP_CODRIVER_HOOKS = {
  "/Script/Boston.PlayerPatrolVehicle:OnRep_Codriver",
  "Function /Script/Boston.PlayerPatrolVehicle:OnRep_Codriver",
  "/Game/Core/Game/Vehicles/Drivable/Base/BP_PlayerPatrolCar.BP_PlayerPatrolCar_C:OnRep_Codriver",
}

local TOGGLE_ALPR_HOOKS = {
  "/Game/Core/Game/Abilities/PatrolCar/GA_VehicleControlOperation_ToggleAlpr.GA_VehicleControlOperation_ToggleAlpr_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/PatrolCar/GA_VehicleControlOperation_ToggleAlpr.GA_VehicleControlOperation_ToggleAlpr_C:K2_ActivateAbility",
}

-- MP-02a: Vehicle fire hooks.
local FIRE_REP_HP_HOOKS = {
  "/Script/Boston.ExtinguishableFire:OnRep_HP",
  "Function /Script/Boston.ExtinguishableFire:OnRep_HP",
  "/Game/Art/Effects/BurningCar/BP_ExtinguishableFire.BP_ExtinguishableFire_C:OnRep_HP",
}

local FIRE_HP_CHANGED_HOOKS = {
  "/Script/Boston.ExtinguishableFire:HandleHPChanged",
  "Function /Script/Boston.ExtinguishableFire:HandleHPChanged",
  "/Game/Art/Effects/BurningCar/BP_ExtinguishableFire.BP_ExtinguishableFire_C:HandleHPChanged",
}

-- MP-02b: Ragdoll / Taser NPC resync hooks.
local RAGDOLL_REP_HOOKS = {
  "/Game/Core/Game/Characters/Pedestrians/BP_RagdollComponent.BP_RagdollComponent_C:OnRep_bIsRagdolling",
  "Function /Game/Core/Game/Characters/Pedestrians/BP_RagdollComponent.BP_RagdollComponent_C:OnRep_bIsRagdolling",
}

local RAGDOLL_STOP_HOOKS = {
  "/Game/Core/Game/Characters/Pedestrians/BP_RagdollComponent.BP_RagdollComponent_C:Multicast_StopSimulation",
  "Function /Game/Core/Game/Characters/Pedestrians/BP_RagdollComponent.BP_RagdollComponent_C:Multicast_StopSimulation",
}

-- MP-07: Distance-free Coop point sharing hooks.
local ENCOUNTER_CREATE_SINGLE_HOOKS = {
  "/Script/Boston.EncounterReportComponent:CreateOrJoinEncounter_SingleEntity",
  "Function /Script/Boston.EncounterReportComponent:CreateOrJoinEncounter_SingleEntity",
}

local ENCOUNTER_CREATE_MULTI_HOOKS = {
  "/Script/Boston.EncounterReportComponent:CreateOrJoinEncounter_MultipleEntities",
  "Function /Script/Boston.EncounterReportComponent:CreateOrJoinEncounter_MultipleEntities",
}

local ENCOUNTER_ADD_ACTION_HOOKS = {
  "/Script/Boston.EncounterReportComponent:AddAction",
  "Function /Script/Boston.EncounterReportComponent:AddAction",
}

local CLIENT_RESTART_HOOKS = {
  "/Script/Engine.PlayerController:ClientRestart",
}

local function prune_bounded(tbl, max_size)
  local oldest_id = nil
  local oldest_at = math.huge
  local count = 0
  for id, ref in pairs(tbl) do
    if not UEBridge.IsValidObject(ref.obj) then
      tbl[id] = nil
    else
      count = count + 1
      if ref.at < oldest_at then
        oldest_at = ref.at
        oldest_id = id
      end
    end
  end
  if count > max_size and oldest_id then
    tbl[oldest_id] = nil
    count = count - 1
  end
  return count
end

local function register_bounded(tbl, count, max_size, obj)
  if not UEBridge.IsValidObject(obj) then
    return count
  end
  local id = UEBridge.GetFullNameSafe(obj)
  if id == "<invalid>" or id == "<unknown>" or id:find("Default__", 1, true) then
    return count
  end
  if not tbl[id] then
    if count >= max_size then
      count = prune_bounded(tbl, max_size)
    end
    tbl[id] = { obj = obj, at = UEBridge.now_sec() }
    count = count + 1
  else
    tbl[id].obj = obj
    tbl[id].at = UEBridge.now_sec()
  end
  return count
end

local function read_vec3(vec)
  if vec == nil then
    return nil
  end
  local ok, x, y, z = pcall(function()
    return vec.X or vec.x, vec.Y or vec.y, vec.Z or vec.z
  end)
  if not ok or type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number" then
    return nil
  end
  return { x = x, y = y, z = z }
end

local function distance_3d(a, b)
  if not a or not b then
    return nil
  end
  local dx = a.x - b.x
  local dy = a.y - b.y
  local dz = a.z - b.z
  return math.sqrt(dx * dx + dy * dy + dz * dz)
end

-- ============================================================================
-- MP-03b: BackgroundCheck / PoliceComputer Coop Sync
-- ============================================================================

local function resolve_encounter_history_component()
  local gs = UEBridge.GetGameState()
  if UEBridge.IsValidObject(gs) then
    local ok_h, hist = UEBridge.SafeInvoke(gs, "GetEncounterEntityHistoryComponent")
    if ok_h and UEBridge.IsValidObject(hist) then
      return hist
    end
    local prop_h = UEBridge.SafeGetProperty(gs, "EncounterEntityHistoryComponent")
    if UEBridge.IsValidObject(prop_h) then
      return prop_h
    end
  end
  return UEBridge.FindFirstCached("EncounterEntityHistoryComponent")
end

local function resolve_local_player_state()
  local pc = UEBridge.GetLocalPlayerController()
  if UEBridge.IsValidObject(pc) then
    local ps = UEBridge.SafeGetProperty(pc, "PlayerState")
    if UEBridge.IsValidObject(ps) then
      return ps
    end
  end
  return UEBridge.FindFirstCached("PsPlayerState")
end

local function refresh_background_check_widget(app_widget)
  local widget = UEBridge.IsValidObject(app_widget) and app_widget or last_bg_app
  if not UEBridge.IsValidObject(widget) then
    widget = UEBridge.FindFirstCached("WBP_BackgroundCheck_App_C")
  end
  if not UEBridge.IsValidObject(widget) then
    return
  end
  local active, ok_a = UEBridge.SafeGetProperty(widget, "bIsWidgetActive")
  if ok_a and active == false then
    return
  end
  local hist = resolve_encounter_history_component()
  if UEBridge.IsValidObject(hist) then
    local ok_d, entries = UEBridge.SafeInvoke(hist, "GetDisplayData")
    if ok_d and entries ~= nil then
      UEBridge.SafeInvoke(widget, "SetEntries", entries)
    end
  end
  UEBridge.SafeInvoke(widget, "HandleEntriesChanged")
end

local function trigger_client_background_check_sync(app_widget)
  if not mod_cfg or not mod_cfg.CoopSyncFix.Enabled or not mod_cfg.CoopSyncFix.FixBackgroundCheckSync then
    return
  end
  local allowed, role = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end
  if UEBridge.IsValidObject(app_widget) then
    last_bg_app = app_widget
  end

  local now = UEBridge.now_sec()
  local decision = PatrolRules.evaluate_background_check_sync(state, {
    side = "client_open",
    is_host = (role ~= "Guest"),
  }, now, mod_cfg.CoopSyncFix)
  if not decision.should_sync then
    return
  end

  local ps = resolve_local_player_state()
  local requested = false
  if UEBridge.IsValidObject(ps) then
    requested = UEBridge.SafeInvoke(ps, "SetRelevancyForEncounterHistory", true) == true
    if not requested then
      requested = UEBridge.SafeInvoke(ps, "Server_SetRelevancyForEncounterHistory", true) == true
    end
  end

  PatrolRules.mark_background_check_synced(state, "client_open", now)
  ModLog.Debug(string.format(
    "CoopSyncFix (MP-03b) requested EncounterHistory relevancy (role=%s, requested=%s).",
    tostring(role),
    tostring(requested)
  ))

  local target_widget = app_widget
  UEBridge.SafeExecuteWithDelay(math.floor(decision.first_delay_ms), function()
    refresh_background_check_widget(target_widget)
  end)
  UEBridge.SafeExecuteWithDelay(math.floor(decision.second_delay_ms), function()
    refresh_background_check_widget(target_widget)
  end)
end

local function on_host_history_mutated(self_ctx)
  if not mod_cfg or not mod_cfg.CoopSyncFix.Enabled or not mod_cfg.CoopSyncFix.FixBackgroundCheckSync then
    return
  end
  local role, has_auth, is_coop = UEBridge.GetNetworkAuthority()
  local allowed = UEBridge.CanRunModule("HostAuthoritative", mod_cfg) and UEBridge.HasServerAuthority()
  local now = UEBridge.now_sec()
  local decision = PatrolRules.evaluate_background_check_sync(state, {
    side = "host_propagate",
    is_host = (allowed and has_auth == true),
    is_coop = (is_coop == true),
  }, now, mod_cfg.CoopSyncFix)
  if not decision.should_sync then
    return
  end

  local hist = self_ctx and self_ctx:get() or resolve_encounter_history_component()
  if not UEBridge.IsValidObject(hist) then
    return
  end
  local pushed = UEBridge.SafeInvoke(hist, "SetRelevancyForClient", true) == true
  PatrolRules.mark_background_check_synced(state, "host_propagate", now)
  if pushed then
    ModLog.Debug("CoopSyncFix (MP-03b) propagated EncounterEntityHistory relevancy to Coop client (role=" .. tostring(role) .. ").")
  end
end

-- ============================================================================
-- MP-03a: ALPR Client / Codriver Resync
-- ============================================================================

local function run_alpr_client_sync(reason_tag)
  if not mod_cfg or not mod_cfg.CoopSyncFix.Enabled or not mod_cfg.CoopSyncFix.FixAlprClientSync then
    return
  end
  local allowed, role = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end
  local _, has_auth, is_coop = UEBridge.GetNetworkAuthority()

  tracked_alpr_count = prune_bounded(tracked_alpr_comps, MAX_TRACKED_COOP_OBJECTS)
  tracked_alpr_widget_count = prune_bounded(tracked_alpr_widgets, MAX_TRACKED_COOP_OBJECTS)

  local now = UEBridge.now_sec()
  local decision = PatrolRules.evaluate_alpr_client_sync(state, {
    is_host = (has_auth == true),
    is_coop = (is_coop == true),
    has_alpr_comp = (tracked_alpr_count > 0),
    has_alpr_widget = (tracked_alpr_widget_count > 0),
  }, now, mod_cfg.CoopSyncFix)
  if not decision.should_sync then
    return
  end

  local active_comp = nil
  for _, ref in pairs(tracked_alpr_comps) do
    if UEBridge.IsValidObject(ref.obj) then
      active_comp = ref.obj
      UEBridge.SafeInvoke(ref.obj, "SetActive", true, false)
      UEBridge.SafeInvoke(ref.obj, "SetComponentTickEnabled", true)
    end
  end

  local active_widget = nil
  for _, ref in pairs(tracked_alpr_widgets) do
    if UEBridge.IsValidObject(ref.obj) then
      active_widget = ref.obj
      local ok_p, pc = UEBridge.SafeInvoke(ref.obj, "GetOwningPlayer")
      if ok_p and UEBridge.IsValidObject(pc) then
        local mc = UEBridge.GetMenuController(pc)
        if UEBridge.IsValidObject(mc) then
          local ok_req, gui_req = UEBridge.SafeInvoke(mc, "GetALPRGuiRequest")
          if ok_req and UEBridge.IsValidObject(gui_req) then
            local q2 = UEBridge.SafeGetProperty(gui_req, "LicensePlateDataQ2")
            if q2 ~= nil then
              UEBridge.SafeInvoke(ref.obj, "Q2Update")
            end
          elseif is_coop and role == "Guest" then
            ModLog.Once(
              "mp03a_alpr_req_nil",
              "INFO",
              "CoopSyncFix (MP-03a) ALPR GuiRequest is nil on Coop Guest after seat change; awaiting Host/CXXHeaderDump confirmation."
            )
          end
        end
      end
    end
  end

  if UEBridge.IsValidObject(active_comp) then
    local comp_req = UEBridge.SafeGetProperty(active_comp, "GuiRequest")
    if comp_req == nil and is_coop and role == "Guest" then
      ModLog.Once(
        "mp03a_comp_req_nil",
        "INFO",
        "CoopSyncFix (MP-03a) BP_PatrolVehicleALPRComponent.GuiRequest is nil on Coop Guest (" .. tostring(reason_tag) .. ")."
      )
    end
  end

  PatrolRules.mark_alpr_synced(state, now)
  ModLog.Debug(string.format(
    "CoopSyncFix (MP-03a) synced ALPR state (%s, role=%s, comps=%d, widgets=%d, widgetValid=%s).",
    tostring(reason_tag),
    tostring(role),
    tracked_alpr_count,
    tracked_alpr_widget_count,
    tostring(UEBridge.IsValidObject(active_widget))
  ))
end

local function schedule_alpr_sync(reason_tag)
  if not mod_cfg or not mod_cfg.CoopSyncFix.Enabled or not mod_cfg.CoopSyncFix.FixAlprClientSync then
    return
  end
  UEBridge.SafeExecuteWithDelay(math.floor(300), function()
    run_alpr_client_sync(reason_tag)
  end)
end

-- ============================================================================
-- MP-02a: Vehicle Fire Visual / Audio Resync (ClientSafe)
-- ============================================================================

local function resync_vehicle_fire(fire_actor)
  if not mod_cfg or not mod_cfg.CoopSyncFix.Enabled or not mod_cfg.CoopSyncFix.ResyncVehicleFire then
    return
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed or not UEBridge.IsValidObject(fire_actor) then
    return
  end
  local fire_id = UEBridge.GetFullNameSafe(fire_actor)
  if fire_id == "<invalid>" or fire_id == "<unknown>" or fire_id:find("Default__", 1, true) then
    return
  end

  local hp, ok_hp = UEBridge.SafeGetProperty(fire_actor, "HP")
  if not ok_hp or type(hp) ~= "number" then
    return
  end

  local now = UEBridge.now_sec()
  local decision = PatrolRules.evaluate_vehicle_fire_resync(state, fire_id, { hp = hp }, now, mod_cfg.CoopSyncFix)
  if not decision.should_sync then
    return
  end

  local fire_fx = UEBridge.SafeGetProperty(fire_actor, "CarBurningFire")
  local smoke_fx = UEBridge.SafeGetProperty(fire_actor, "CarExtinguishedSmoke")
  local flicker = UEBridge.SafeGetProperty(fire_actor, "Flicker")

  if decision.action == "activate_fire" then
    UEBridge.SafeInvoke(fire_actor, "SetActorHiddenInGame", false)
    if UEBridge.IsValidObject(fire_fx) then
      UEBridge.SafeInvoke(fire_fx, "SetHiddenInGame", false, true)
      UEBridge.SafeInvoke(fire_fx, "SetVisibility", true, true)
      UEBridge.SafeInvoke(fire_fx, "Activate", true)
    end
    if UEBridge.IsValidObject(flicker) then
      UEBridge.SafeInvoke(flicker, "SetVisibility", true, false)
      UEBridge.SafeInvoke(flicker, "SetActive", true, false)
    end
  else
    if UEBridge.IsValidObject(fire_fx) then
      UEBridge.SafeInvoke(fire_fx, "Deactivate")
      UEBridge.SafeInvoke(fire_fx, "SetVisibility", false, true)
    end
    if UEBridge.IsValidObject(flicker) then
      UEBridge.SafeInvoke(flicker, "SetVisibility", false, false)
    end
    if UEBridge.IsValidObject(smoke_fx) then
      UEBridge.SafeInvoke(smoke_fx, "SetVisibility", true, true)
      UEBridge.SafeInvoke(smoke_fx, "Activate", true)
    end
  end

  PatrolRules.mark_vehicle_fire_synced(state, fire_id, now)
  ModLog.Debug(string.format("CoopSyncFix (MP-02a) resynced BP_ExtinguishableFire (%s, hp=%.1f, action=%s).", fire_id, hp, tostring(decision.action)))
end

local function schedule_fire_resync(fire_actor)
  if not mod_cfg or not mod_cfg.CoopSyncFix.Enabled or not mod_cfg.CoopSyncFix.ResyncVehicleFire then
    return
  end
  UEBridge.SafeExecuteWithDelay(math.floor(150), function()
    resync_vehicle_fire(fire_actor)
  end)
end

-- ============================================================================
-- MP-02b: Ragdoll / Taser Disappearing NPC Mesh Resync (ClientSafe)
-- ============================================================================

local function resync_ragdoll_owner(ragdoll_comp, npc_actor)
  if not mod_cfg or not mod_cfg.CoopSyncFix.Enabled or not mod_cfg.CoopSyncFix.ResyncRagdollNpc then
    return
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end

  local npc = npc_actor
  if not UEBridge.IsValidObject(npc) and UEBridge.IsValidObject(ragdoll_comp) then
    local ok_own, owner = UEBridge.SafeInvoke(ragdoll_comp, "GetOwner")
    if ok_own and UEBridge.IsValidObject(owner) then
      npc = owner
    end
  end
  if not UEBridge.IsValidObject(npc) then
    return
  end

  -- Resolve BP_RagdollComponent on the NPC when triggered via OnRep_IsRepresentingNpc so we never
  -- interrupt an NPC that is genuinely mid-ragdoll.
  if not UEBridge.IsValidObject(ragdoll_comp) then
    local found_rc = UEBridge.SafeGetProperty(npc, "BP_RagdollComponent")
    if UEBridge.IsValidObject(found_rc) then
      ragdoll_comp = found_rc
    end
  end

  local is_ragdolling = false
  if UEBridge.IsValidObject(ragdoll_comp) then
    local val_r, ok_r = UEBridge.SafeGetProperty(ragdoll_comp, "bIsRagdolling")
    if ok_r and type(val_r) == "boolean" then
      is_ragdolling = val_r
    end
  end

  local body_mesh = UEBridge.SafeGetProperty(npc, "BodyMesh")
  if not UEBridge.IsValidObject(body_mesh) then
    return
  end

  local hidden_val, ok_h = UEBridge.SafeGetProperty(body_mesh, "bHiddenInGame")
  local mesh_hidden = (ok_h and hidden_val == true)

  local ok_aloc, raw_aloc = UEBridge.SafeInvoke(npc, "K2_GetActorLocation")
  local ok_mloc, raw_mloc = UEBridge.SafeInvoke(body_mesh, "K2_GetComponentLocation")
  local drift_cm = nil
  if ok_aloc and ok_mloc then
    drift_cm = distance_3d(read_vec3(raw_aloc), read_vec3(raw_mloc))
  end

  local npc_id = UEBridge.GetFullNameSafe(npc)
  local now = UEBridge.now_sec()
  local decision = PatrolRules.evaluate_ragdoll_resync(state, npc_id, {
    is_ragdolling = is_ragdolling,
    mesh_hidden = mesh_hidden,
    drift_cm = drift_cm,
  }, now, mod_cfg.CoopSyncFix)
  if not decision.should_resync then
    return
  end

  if decision.needs_reattach then
    UEBridge.SafeInvoke(body_mesh, "SetAllBodiesSimulatePhysics", false)
    if UEBridge.IsValidObject(ragdoll_comp) then
      UEBridge.SafeInvoke(ragdoll_comp, "StopRagdolling_Internal")
    end
    local cap = UEBridge.SafeGetProperty(npc, "NpcCapsuleCollisionComponent")
    if not UEBridge.IsValidObject(cap) then
      cap = UEBridge.SafeGetProperty(npc, "CapsuleComponent")
    end
    if UEBridge.IsValidObject(cap) then
      UEBridge.SafeInvoke(cap, "ForceUpdateChildTransforms")
    end
    UEBridge.SafeInvoke(body_mesh, "ForceUpdateChildTransforms")
  end

  if decision.needs_visibility or decision.needs_reattach then
    UEBridge.SafeInvoke(body_mesh, "SetHiddenInGame", false, true)
    UEBridge.SafeInvoke(body_mesh, "SetVisibility", true, true)
  end

  PatrolRules.mark_ragdoll_synced(state, npc_id, now)
  ModLog.Info(string.format(
    "CoopSyncFix (MP-02b) resynced post-ragdoll NPC mesh (%s, reason=%s, drift=%.0fcm).",
    tostring(npc_id),
    tostring(decision.reason),
    drift_cm or -1.0
  ))
end

local function mark_npc_ragdolled(ragdoll_comp, npc_actor)
  local npc = npc_actor
  if not UEBridge.IsValidObject(npc) and UEBridge.IsValidObject(ragdoll_comp) then
    local ok_own, owner = UEBridge.SafeInvoke(ragdoll_comp, "GetOwner")
    if ok_own and UEBridge.IsValidObject(owner) then
      npc = owner
    end
  end
  if not UEBridge.IsValidObject(npc) then
    return nil
  end
  local npc_id = UEBridge.GetFullNameSafe(npc)
  if npc_id == "<invalid>" or npc_id == "<unknown>" then
    return nil
  end
  local now = UEBridge.now_sec()
  recently_ragdolled_npcs[npc_id] = now
  for k, ts in pairs(recently_ragdolled_npcs) do
    if (now - ts) > RECENT_RAGDOLL_WINDOW_SEC then
      recently_ragdolled_npcs[k] = nil
    end
  end
  return npc_id
end

local function schedule_ragdoll_resync(ragdoll_comp, npc_actor, from_ragdoll_event)
  if not mod_cfg or not mod_cfg.CoopSyncFix.Enabled or not mod_cfg.CoopSyncFix.ResyncRagdollNpc then
    return
  end
  local key_obj = UEBridge.IsValidObject(npc_actor) and npc_actor or ragdoll_comp
  if not UEBridge.IsValidObject(key_obj) then
    return
  end
  if from_ragdoll_event then
    mark_npc_ragdolled(ragdoll_comp, npc_actor)
  end
  local key = UEBridge.GetFullNameSafe(key_obj)
  if pending_ragdoll_resyncs[key] or pending_ragdoll_count >= MAX_PENDING_RAGDOLL_RESYNCS then
    return
  end
  pending_ragdoll_resyncs[key] = true
  pending_ragdoll_count = pending_ragdoll_count + 1
  local delay_ms = math.max(200, math.floor(mod_cfg.CoopSyncFix.RagdollResyncDelayMs or 1500))
  local scheduled = UEBridge.SafeExecuteWithDelay(delay_ms, function()
    if pending_ragdoll_resyncs[key] then
      pending_ragdoll_resyncs[key] = nil
      pending_ragdoll_count = math.max(0, pending_ragdoll_count - 1)
    end
    resync_ragdoll_owner(ragdoll_comp, npc_actor)
  end)
  if not scheduled then
    pending_ragdoll_resyncs[key] = nil
    pending_ragdoll_count = math.max(0, pending_ragdoll_count - 1)
  end
end

-- ============================================================================
-- MP-07: Share Coop Points at Any Distance (DA_EncounterCategoryData + EncounterReportComponent)
-- ============================================================================

local function resolve_encounter_report_component(explicit_comp)
  if UEBridge.IsValidObject(explicit_comp) then
    cached_encounter_report_comp = explicit_comp
    return explicit_comp
  end
  if UEBridge.IsValidObject(cached_encounter_report_comp) then
    return cached_encounter_report_comp
  end
  local gs = UEBridge.GetGameState()
  if UEBridge.IsValidObject(gs) then
    local ok_fn, comp = UEBridge.SafeInvoke(gs, "GetEncounterReportComponent")
    if ok_fn and UEBridge.IsValidObject(comp) then
      cached_encounter_report_comp = comp
      return comp
    end
    local prop_comp = UEBridge.SafeGetProperty(gs, "EncounterReportComponent")
    if UEBridge.IsValidObject(prop_comp) then
      cached_encounter_report_comp = prop_comp
      return prop_comp
    end
  end
  local found = UEBridge.FindFirstCached("EncounterReportComponent")
  if UEBridge.IsValidObject(found) then
    cached_encounter_report_comp = found
    return found
  end
  return nil
end

local function expand_encounter_category_distances(target_dist_m)
  if encounter_distances_expanded then
    return true
  end
  local dist = tonumber(target_dist_m) or 1000000.0
  local data_asset = nil
  local ok_s, obj = pcall(StaticFindObject, "/Game/Balancing/Encounter/DA_EncounterCategoryData.DA_EncounterCategoryData")
  if ok_s and UEBridge.IsValidObject(obj) then
    data_asset = obj
  else
    data_asset = UEBridge.FindFirstCached("EncounterCategoryData")
  end
  if not UEBridge.IsValidObject(data_asset) then
    return false
  end

  local cat_map, ok_map = UEBridge.SafeGetProperty(data_asset, "CategoryToData")
  if not ok_map or cat_map == nil then
    return false
  end

  local updated = 0
  pcall(function()
    if cat_map.ForEach ~= nil then
      cat_map:ForEach(function(key_ref, val_ref)
        local elem = val_ref
        if type(val_ref) == "userdata" and val_ref.get ~= nil then
          local ok_g, unwrapped = pcall(function()
            return val_ref:get()
          end)
          if ok_g and unwrapped ~= nil then
            elem = unwrapped
          end
        end
        if elem ~= nil then
          local key_id = tostring(updated + 1)
          pcall(function()
            if key_ref ~= nil then
              key_id = UEBridge.ToNameString(key_ref.get and key_ref:get() or key_ref)
            end
          end)
          local ok_w = pcall(function()
            if saved_encounter_distances[key_id] == nil then
              saved_encounter_distances[key_id] = {
                leave = elem.AutoLeaveDistance,
                join = elem.AutoJoinDistance,
              }
            end
            elem.AutoLeaveDistance = dist
            elem.AutoJoinDistance = dist
          end)
          if ok_w then
            updated = updated + 1
          end
        end
      end)
    end
  end)

  if updated > 0 then
    encounter_distances_expanded = true
    ModLog.Once(
      "mp07_encounter_dist_expanded",
      "INFO",
      string.format("CoopSyncFix (MP-07) expanded AutoLeaveDistance/AutoJoinDistance to %.0fm across %d encounter categories.", dist, updated)
    )
    return true
  end
  return false
end

local function collect_session_players()
  local players = {}
  local count = 0
  local gs = UEBridge.GetGameState()
  if not UEBridge.IsValidObject(gs) then
    return players, 0
  end
  local pa, ok_pa = UEBridge.SafeGetProperty(gs, "PlayerArray")
  if not ok_pa or pa == nil then
    return players, 0
  end
  pcall(function()
    local n = (pa.GetArrayNum ~= nil) and pa:GetArrayNum() or #pa
    if type(n) ~= "number" or n <= 0 then
      return
    end
    for i = 1, math.min(n, 4) do
      local ps = pa[i]
      if UEBridge.IsValidObject(ps) then
        count = count + 1
        local pawn = UEBridge.SafeGetProperty(ps, "PawnPrivate")
        players[#players + 1] = {
          state = ps,
          pawn = UEBridge.IsValidObject(pawn) and pawn or nil,
        }
      end
    end
  end)
  return players, count
end

local function is_player_already_in_encounter(comp, enc_id, entry)
  if entry.pawn then
    local ok1, res1 = UEBridge.SafeInvoke(comp, "IsPlayerInEncounter", enc_id, entry.pawn)
    if ok1 and res1 == true then
      return true
    end
    local ok2, res2 = UEBridge.SafeInvoke(comp, "IsPlayerInEncounter", entry.pawn, enc_id)
    if ok2 and res2 == true then
      return true
    end
  end
  if entry.state then
    local ok3, res3 = UEBridge.SafeInvoke(comp, "IsPlayerInEncounter", enc_id, entry.state)
    if ok3 and res3 == true then
      return true
    end
  end
  return false
end

local function join_player_into_encounter(comp, enc_id, entry, local_pc, server_auth)
  if server_auth then
    if entry.pawn then
      if UEBridge.SafeInvoke(comp, "JoinEncounter", enc_id, entry.pawn) == true then
        return true
      end
      if UEBridge.SafeInvoke(comp, "JoinEncounter", entry.pawn, enc_id) == true then
        return true
      end
    end
    if entry.state then
      if UEBridge.SafeInvoke(comp, "JoinEncounter", enc_id, entry.state) == true then
        return true
      end
    end
  end
  if UEBridge.IsValidObject(local_pc) then
    if UEBridge.SafeInvoke(local_pc, "Server_JoinEncounter", enc_id) == true then
      return true
    end
  end
  return false
end

local function sync_coop_points_any_distance(explicit_comp, force_expand_only)
  if not mod_cfg or not mod_cfg.CoopSyncFix.Enabled or not mod_cfg.CoopSyncFix.SharePointsAtAnyDistance then
    return
  end
  local players, player_count = collect_session_players()
  local now = UEBridge.now_sec()
  local decision = PatrolRules.evaluate_coop_points_sharing(state, {
    player_count = player_count,
    force_expand_only = force_expand_only == true,
  }, now, mod_cfg.CoopSyncFix)
  if not decision.should_sync then
    return
  end

  if decision.should_expand_distances then
    expand_encounter_category_distances(decision.target_distance_m)
  end

  if not decision.should_join_all_players then
    return
  end

  local comp = resolve_encounter_report_component(explicit_comp)
  if not UEBridge.IsValidObject(comp) then
    return
  end

  local ok_act, active_encounters = UEBridge.SafeInvoke(comp, "GetCurrentlyActiveEncounters")
  if not ok_act or active_encounters == nil then
    active_encounters = UEBridge.SafeGetProperty(comp, "CurrentlyActiveEncounters")
  end
  if active_encounters == nil then
    return
  end

  local local_pc = UEBridge.GetLocalPlayerController()
  local server_auth = UEBridge.HasServerAuthority()
  local joined_any = false
  pcall(function()
    local n = (active_encounters.GetArrayNum ~= nil) and active_encounters:GetArrayNum() or #active_encounters
    if type(n) ~= "number" or n <= 0 then
      return
    end
    for i = 1, math.min(n, 16) do
      local enc = active_encounters[i]
      if enc ~= nil then
        local enc_id = nil
        if type(enc) == "number" then
          enc_id = enc
        else
          if server_auth then
            pcall(function()
              enc.bAllowAutoLeaveEncounter = false
            end)
          end
          local ok_id, found_id = pcall(function()
            return enc.Id or enc.EncounterId or enc.CaseNumber
          end)
          if ok_id and found_id ~= nil then
            enc_id = found_id
          end
        end

        if enc_id ~= nil then
          if server_auth then
            UEBridge.SafeInvoke(comp, "SetAllowAutoLeaveForEncounterWithId", enc_id, false)
          end
          for j = 1, #players do
            local entry = players[j]
            if not is_player_already_in_encounter(comp, enc_id, entry) then
              if join_player_into_encounter(comp, enc_id, entry, local_pc, server_auth) then
                joined_any = true
              end
            end
          end
        end
      end
    end
  end)

  PatrolRules.mark_coop_points_synced(state, now)
  if joined_any then
    ModLog.Once("mp07_shared_join_ok", "INFO", "CoopSyncFix (MP-07) joined partner into active encounter for distance-free point sharing.")
  end
end

-- ============================================================================
-- Initialization
-- ============================================================================

function CoopSyncFix.init(cfg)
  mod_cfg = cfg
  state = PatrolRules.create_coop_sync_state()
  tracked_alpr_comps = {}
  tracked_alpr_count = 0
  tracked_alpr_widgets = {}
  tracked_alpr_widget_count = 0
  last_bg_app = nil
  recently_ragdolled_npcs = {}
  pending_ragdoll_resyncs = {}
  pending_ragdoll_count = 0
  encounter_distances_expanded = false
  cached_encounter_report_comp = nil

  local sec = cfg.CoopSyncFix
  if not sec.Enabled then
    ModLog.Debug("CoopSyncFix disabled in config.ini.")
    return
  end

  if sec.FixBackgroundCheckSync then
    UEBridge.SafeRegisterHook("MP03b.BgOpenApp", BG_OPEN_APP_HOOKS, nil, function(self_ctx)
      trigger_client_background_check_sync(self_ctx and self_ctx:get() or nil)
    end)
    UEBridge.SafeRegisterHook("MP03b.PhoneBg", PHONE_BG_HOOKS, nil, function()
      trigger_client_background_check_sync(nil)
    end)
    UEBridge.SafeRegisterHook("MP03b.BoardCompDriver", BOARD_COMP_DRIVER_HOOKS, nil, function()
      trigger_client_background_check_sync(nil)
    end)
    UEBridge.SafeRegisterHook("MP03b.BoardCompCodriver", BOARD_COMP_CODRIVER_HOOKS, nil, function()
      trigger_client_background_check_sync(nil)
    end)

    UEBridge.SafeRegisterHook("MP03b.HistAddNpc", HISTORY_ADD_NPC_HOOKS, nil, on_host_history_mutated)
    UEBridge.SafeRegisterHook("MP03b.HistAddTraffic", HISTORY_ADD_TRAFFIC_HOOKS, nil, on_host_history_mutated)
    UEBridge.SafeRegisterHook("MP03b.HistAddParked", HISTORY_ADD_PARKED_HOOKS, nil, on_host_history_mutated)
    UEBridge.SafeRegisterHook("MP03b.HistUpdReg", HISTORY_UPDATE_REG_HOOKS, nil, on_host_history_mutated)
    UEBridge.SafeRegisterHook("MP03b.HistUpdVisa", HISTORY_UPDATE_VISA_HOOKS, nil, on_host_history_mutated)
    UEBridge.SafeRegisterHook("MP03b.HistUpdCrime", HISTORY_UPDATE_CRIME_HOOKS, nil, on_host_history_mutated)
  end

  if sec.FixAlprClientSync then
    UEBridge.SafeNotifyOnNewObject(ALPR_COMP_CLASS_PATH, function(obj)
      tracked_alpr_count = register_bounded(tracked_alpr_comps, tracked_alpr_count, MAX_TRACKED_COOP_OBJECTS, obj)
    end)
    UEBridge.SafeNotifyOnNewObject(ALPR_WIDGET_CLASS_PATH, function(obj)
      tracked_alpr_widget_count = register_bounded(tracked_alpr_widgets, tracked_alpr_widget_count, MAX_TRACKED_COOP_OBJECTS, obj)
    end)

    UEBridge.SafeRegisterHook("MP03a.DriverAdded", CAR_DRIVER_ADDED_HOOKS, nil, function()
      schedule_alpr_sync("HandleDriverAdded")
    end)
    UEBridge.SafeRegisterHook("MP03a.CodriverAdded", CAR_CODRIVER_ADDED_HOOKS, nil, function()
      schedule_alpr_sync("HandleCodriverAdded")
    end)
    UEBridge.SafeRegisterHook("MP03a.RepDriver", CAR_REP_DRIVER_HOOKS, nil, function()
      schedule_alpr_sync("OnRep_Driver")
    end)
    UEBridge.SafeRegisterHook("MP03a.RepCodriver", CAR_REP_CODRIVER_HOOKS, nil, function()
      schedule_alpr_sync("OnRep_Codriver")
    end)
    UEBridge.SafeRegisterHook("MP03a.ToggleAlpr", TOGGLE_ALPR_HOOKS, nil, function()
      schedule_alpr_sync("ToggleAlpr")
    end)
  end

  if sec.ResyncVehicleFire then
    UEBridge.SafeNotifyOnNewObject(FIRE_CLASS_PATH, function(fire_obj)
      schedule_fire_resync(fire_obj)
    end)
    UEBridge.SafeRegisterHook("MP02a.FireRepHP", FIRE_REP_HP_HOOKS, nil, function(self_ctx)
      schedule_fire_resync(self_ctx and self_ctx:get() or nil)
    end)
    UEBridge.SafeRegisterHook("MP02a.FireHPChanged", FIRE_HP_CHANGED_HOOKS, nil, function(self_ctx)
      schedule_fire_resync(self_ctx and self_ctx:get() or nil)
    end)
  end

  if sec.ResyncRagdollNpc then
    -- Hook only ragdoll-specific callbacks (never HumanoidNpcActor:OnRep_IsRepresentingNpc, which fires
    -- constantly across the open world as pedestrians stream in/out and causes Coop driving hitches).
    UEBridge.SafeRegisterHook("MP02b.RagdollRep", RAGDOLL_REP_HOOKS, nil, function(self_ctx)
      schedule_ragdoll_resync(self_ctx and self_ctx:get() or nil, nil, true)
    end)
    UEBridge.SafeRegisterHook("MP02b.RagdollStop", RAGDOLL_STOP_HOOKS, nil, function(self_ctx)
      schedule_ragdoll_resync(self_ctx and self_ctx:get() or nil, nil, true)
    end)
  end

  if sec.SharePointsAtAnyDistance then
    UEBridge.SafeRegisterHook("MP07.EncounterSingle", ENCOUNTER_CREATE_SINGLE_HOOKS, nil, function(self_ctx)
      local comp = self_ctx and self_ctx:get() or nil
      UEBridge.SafeExecuteWithDelay(math.floor(150), function()
        sync_coop_points_any_distance(comp, false)
      end)
    end)
    UEBridge.SafeRegisterHook("MP07.EncounterMulti", ENCOUNTER_CREATE_MULTI_HOOKS, nil, function(self_ctx)
      local comp = self_ctx and self_ctx:get() or nil
      UEBridge.SafeExecuteWithDelay(math.floor(150), function()
        sync_coop_points_any_distance(comp, false)
      end)
    end)
    UEBridge.SafeRegisterHook("MP07.EncounterAddAction", ENCOUNTER_ADD_ACTION_HOOKS, nil, function(self_ctx)
      local comp = self_ctx and self_ctx:get() or nil
      sync_coop_points_any_distance(comp, false)
    end)
    UEBridge.SafeRegisterHook("MP07.ClientRestart", CLIENT_RESTART_HOOKS, nil, function()
      UEBridge.SafeExecuteWithDelay(math.floor(1200), function()
        sync_coop_points_any_distance(nil, true)
      end)
    end)
  end
end

return CoopSyncFix
