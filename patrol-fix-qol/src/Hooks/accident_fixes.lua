-- ACC-01 (Crashed Trucks & Winch Distance), ACC-02 (Accident Report Link Preservation),
-- and ACC-07 / WNT-02 (Preserve Wanted/Stolen Vehicle & Driver Status Across Accidents).
-- Network scope: HostAuthoritative (Solo and Coop Host; fail-closed on Guests).
-- Zero FindAllOf scans, zero ReceiveTick hooks; bounded caches with TTL eviction.
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local AccidentFixes = {}

local mod_cfg = nil
local state = PatrolRules.create_accident_fix_state()
local wanted_state = PatrolRules.create_accident_wanted_state()
local tracked_sites = {}
local tracked_site_count = 0
local npc_refs = {}
local site_refs = {}
local vanilla_winch_distances = {}

local MAX_TRACKED_SITES = 32
local MAX_NPC_REFS = 64

local ACCIDENT_SITE_CLASS_PATH = "/Game/Core/Game/Traffic/Accidents/BP_AccidentSite.BP_AccidentSite_C"

local CALL_TOW_BASE_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/CallingTowTruck/GA_CallTow_Base.GA_CallTow_Base_C:HandleTowCallFinished",
  "Function /Game/Core/Game/Abilities/Actions/CallingTowTruck/GA_CallTow_Base.GA_CallTow_Base_C:HandleTowCallFinished",
  "/Game/Core/Game/Abilities/Actions/CallingTowTruck/GA_CallTow_Base.GA_CallTow_Base_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/CallingTowTruck/GA_CallTow_Base.GA_CallTow_Base_C:K2_ActivateAbility",
}

local WINCH_ENABLE_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/CarTugging/GA_InteractionCarTuggingEnable.GA_InteractionCarTuggingEnable_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/CarTugging/GA_InteractionCarTuggingEnable.GA_InteractionCarTuggingEnable_C:K2_ActivateAbility",
}

local TOW_CRASHED_CAR_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/CallingTowTruck/GA_CallTowTruckOnCrashedCar.GA_CallTowTruckOnCrashedCar_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/CallingTowTruck/GA_CallTowTruckOnCrashedCar.GA_CallTowTruckOnCrashedCar_C:K2_ActivateAbility",
}

local GIVE_REPORT_START_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/GA_GiveAccidentReport.GA_GiveAccidentReport_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/GA_GiveAccidentReport.GA_GiveAccidentReport_C:K2_ActivateAbility",
}

local GIVE_REPORT_END_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/GA_GiveAccidentReport.GA_GiveAccidentReport_C:K2_OnEndAbility",
  "Function /Game/Core/Game/Abilities/Actions/GA_GiveAccidentReport.GA_GiveAccidentReport_C:K2_OnEndAbility",
}

local ACCIDENT_STATE_CHANGED_HOOKS = {
  "/Script/Boston.AccidentManagerComponent:HandleTrafficVehicleAccidentStateChanged",
  "Function /Script/Boston.AccidentManagerComponent:HandleTrafficVehicleAccidentStateChanged",
}

local WANTED_VEHICLE_REP_HOOKS = {
  "/Script/Boston.WantedVehicleRegistryComponent:OnRep_WantedVehicles",
  "Function /Script/Boston.WantedVehicleRegistryComponent:OnRep_WantedVehicles",
}

local WANTED_VEHICLE_UPD_HOOKS = {
  "/Script/Boston.WantedVehicleRegistryComponent:OnWantedVehicleRegistryUpdated",
  "Function /Script/Boston.WantedVehicleRegistryComponent:OnWantedVehicleRegistryUpdated",
}

local PULLOVER_SNAPSHOT_HOOKS = {
  "/Script/Boston.PullOverInstigatorComponent:Server_TryPullOverVehicle",
  "Function /Script/Boston.PullOverInstigatorComponent:Server_TryPullOverVehicle",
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

local function distance_xy(a, b)
  if not a or not b then
    return math.huge
  end
  local dx = a.x - b.x
  local dy = a.y - b.y
  return math.sqrt(dx * dx + dy * dy)
end

local function prune_tracked_sites()
  local oldest_id = nil
  local oldest_at = math.huge
  local count = 0
  for id, ref in pairs(tracked_sites) do
    if not UEBridge.IsValidObject(ref.obj) then
      tracked_sites[id] = nil
      site_refs[id] = nil
    else
      count = count + 1
      if ref.tracked_at < oldest_at then
        oldest_at = ref.tracked_at
        oldest_id = id
      end
    end
  end
  if count > MAX_TRACKED_SITES and oldest_id then
    tracked_sites[oldest_id] = nil
    site_refs[oldest_id] = nil
    count = count - 1
  end
  tracked_site_count = count
end

local function register_accident_site(site)
  if not UEBridge.IsValidObject(site) then
    return nil
  end
  local id = UEBridge.GetFullNameSafe(site)
  if id == "<invalid>" or id == "<unknown>" or id:find("Default__", 1, true) then
    return nil
  end
  if not tracked_sites[id] then
    if tracked_site_count >= MAX_TRACKED_SITES then
      prune_tracked_sites()
    end
    tracked_sites[id] = { obj = site, tracked_at = UEBridge.now_sec() }
    tracked_site_count = tracked_site_count + 1
  else
    tracked_sites[id].obj = site
  end
  site_refs[id] = site
  return id
end

local function prune_npc_refs()
  local count = 0
  local oldest_id = nil
  local oldest_at = math.huge
  for id, entry in pairs(npc_refs) do
    if not UEBridge.IsValidObject(entry.obj) then
      npc_refs[id] = nil
    else
      count = count + 1
      if entry.at < oldest_at then
        oldest_at = entry.at
        oldest_id = id
      end
    end
  end
  if count > MAX_NPC_REFS and oldest_id then
    npc_refs[oldest_id] = nil
  end
end

local function remember_npc_ref(npc)
  if not UEBridge.IsValidObject(npc) then
    return nil
  end
  local id = UEBridge.GetFullNameSafe(npc)
  if id == "<invalid>" or id == "<unknown>" or id:find("Default__", 1, true) then
    return nil
  end
  prune_npc_refs()
  npc_refs[id] = { obj = npc, at = UEBridge.now_sec() }
  return id
end

local function find_nearest_accident_site(ref_pos)
  if not ref_pos then
    local ch = UEBridge.GetLocalPlayerCharacter()
    ref_pos = read_actor_pos(ch)
  end
  local best_id = nil
  local best_obj = nil
  local best_dist = math.huge

  for id, entry in pairs(tracked_sites) do
    if not UEBridge.IsValidObject(entry.obj) then
      tracked_sites[id] = nil
      site_refs[id] = nil
    else
      local spos = read_actor_pos(entry.obj)
      local d = (ref_pos and spos) and distance_xy(ref_pos, spos) or 0.0
      if d < best_dist then
        best_dist = d
        best_id = id
        best_obj = entry.obj
      end
    end
  end

  if not UEBridge.IsValidObject(best_obj) then
    local fallback = UEBridge.FindFirstCached("BP_AccidentSite_C")
    if UEBridge.IsValidObject(fallback) then
      best_id = register_accident_site(fallback)
      best_obj = fallback
    end
  end

  return best_id, best_obj
end

local function resolve_accident_site_for_entity(entity)
  if UEBridge.IsValidObject(entity) then
    local gs = UEBridge.GetGameState()
    if UEBridge.IsValidObject(gs) then
      local mgr = UEBridge.SafeGetProperty(gs, "AccidentManagerComponent")
      if UEBridge.IsValidObject(mgr) then
        local ok_s, site = UEBridge.SafeInvoke(mgr, "GetAccidentSiteForEntity", entity)
        if ok_s and UEBridge.IsValidObject(site) then
          local sid = register_accident_site(site)
          return sid, site
        end
      end
    end
    local epos = read_actor_pos(entity)
    return find_nearest_accident_site(epos)
  end
  return find_nearest_accident_site(nil)
end

-- ACC-01: Force officer tow fallback when calling tow on crashed/blocked heavy vehicles.
local function on_call_tow_base(self_ctx)
  if not mod_cfg or not mod_cfg.AccidentFixes.Enabled then
    return
  end
  local allowed = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  local is_host = (allowed == true)
  local decision = PatrolRules.evaluate_tow_officer_fallback({ is_host = is_host }, mod_cfg.AccidentFixes)
  if not decision.should_enable_fallback then
    return
  end

  local ab = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(ab) then
    return
  end
  local ok_set = UEBridge.SafeSetProperty(ab, "bCanCallOfficerTowIfTruckFailed", true)
  if ok_set then
    state.tow_fallback_count = state.tow_fallback_count + 1
    ModLog.Debug("AccidentFixes (ACC-01) enabled bCanCallOfficerTowIfTruckFailed on GA_CallTow_Base_C.")
  end
end

-- ACC-01: Optionally relax MaxDistanceTuggingCar on DA_CarTuggingBalancingData.
local function on_winch_enable(self_ctx)
  if not mod_cfg or not mod_cfg.AccidentFixes.Enabled or not mod_cfg.AccidentFixes.RelaxWinchDistance then
    return
  end
  local allowed = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  if not allowed then
    return
  end

  local ab = self_ctx and self_ctx:get() or nil
  local data_asset = nil
  if UEBridge.IsValidObject(ab) then
    data_asset = UEBridge.SafeGetProperty(ab, "BalancingData")
  end
  if not UEBridge.IsValidObject(data_asset) then
    data_asset = UEBridge.FindFirstCached("CarTuggingBalancingData")
  end
  if not UEBridge.IsValidObject(data_asset) then
    return
  end

  local asset_id = UEBridge.GetFullNameSafe(data_asset)
  local cur_dist, ok_d = UEBridge.SafeGetProperty(data_asset, "MaxDistanceTuggingCar")
  if not ok_d or type(cur_dist) ~= "number" or cur_dist <= 0 then
    return
  end

  -- Cache vanilla MaxDistanceTuggingCar once per DataAsset to avoid compounding on repeated calls.
  if vanilla_winch_distances[asset_id] == nil then
    vanilla_winch_distances[asset_id] = cur_dist
  end
  local base_dist = vanilla_winch_distances[asset_id]

  local decision = PatrolRules.evaluate_winch_distance_relax(base_dist, { is_host = true }, mod_cfg.AccidentFixes)
  if not decision.should_apply or type(decision.target_distance) ~= "number" then
    return
  end

  if math.abs(cur_dist - decision.target_distance) > 0.5 then
    local ok_set = UEBridge.SafeSetProperty(data_asset, "MaxDistanceTuggingCar", decision.target_distance)
    if ok_set then
      state.winch_relax_count = state.winch_relax_count + 1
      ModLog.Info(string.format(
        "AccidentFixes (ACC-01) updated MaxDistanceTuggingCar: %.1f -> %.1f (x%.2f).",
        base_dist,
        decision.target_distance,
        mod_cfg.AccidentFixes.WinchMaxDistanceMultiplier
      ))
    end
  end
end

-- ACC-02: Cache (NpcId -> AccidentSite) when towing a crashed car so report link survives towing.
local function on_tow_crashed_car(self_ctx)
  if not mod_cfg or not mod_cfg.AccidentFixes.Enabled or not mod_cfg.AccidentFixes.PreserveAccidentReportLink then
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

  local veh = UEBridge.SafeGetProperty(ab, "InteractibleActor")
  local npc = nil
  if UEBridge.IsValidObject(veh) then
    local ok_drv, drv = UEBridge.SafeInvoke(veh, "GetDriver")
    if ok_drv and UEBridge.IsValidObject(drv) then
      npc = drv
    else
      local ok_any, drv_any = UEBridge.SafeInvoke(veh, "GetDriverAnySeat")
      if ok_any and UEBridge.IsValidObject(drv_any) then
        npc = drv_any
      end
    end
  end
  if not UEBridge.IsValidObject(npc) then
    local ok_inpc, inpc = UEBridge.SafeInvoke(ab, "GetInteractibleNpc")
    if ok_inpc and UEBridge.IsValidObject(inpc) then
      npc = inpc
    end
  end

  local npc_id = remember_npc_ref(npc)
  local site_id = resolve_accident_site_for_entity(UEBridge.IsValidObject(veh) and veh or npc)
  if npc_id and site_id then
    PatrolRules.cache_accident_report_link(state, npc_id, site_id, UEBridge.now_sec(), mod_cfg.AccidentFixes)
    ModLog.Debug(string.format("AccidentFixes (ACC-02) cached link %s -> %s on crashed car tow.", npc_id, site_id))
  end
end

local function on_give_report_start(self_ctx)
  if not mod_cfg or not mod_cfg.AccidentFixes.Enabled or not mod_cfg.AccidentFixes.PreserveAccidentReportLink then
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
  local ok_inpc, npc = UEBridge.SafeInvoke(ab, "GetInteractibleNpc")
  if not ok_inpc or not UEBridge.IsValidObject(npc) then
    npc = UEBridge.SafeGetProperty(ab, "InteractibleActor")
  end
  local npc_id = remember_npc_ref(npc)
  if not npc_id then
    return
  end
  local site_id = resolve_accident_site_for_entity(npc)
  if site_id then
    PatrolRules.cache_accident_report_link(state, npc_id, site_id, UEBridge.now_sec(), mod_cfg.AccidentFixes)
    ModLog.Debug(string.format("AccidentFixes (ACC-02) tracked accident report attempt for %s.", npc_id))
  end
end

local function on_give_report_end(self_ctx)
  if not mod_cfg or not mod_cfg.AccidentFixes.Enabled or not mod_cfg.AccidentFixes.PreserveAccidentReportLink then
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
  local cancelled, ok_c = UEBridge.SafeGetProperty(ab, "bWasCancelled")
  local ok_inpc, npc = UEBridge.SafeInvoke(ab, "GetInteractibleNpc")
  if not ok_inpc or not UEBridge.IsValidObject(npc) then
    npc = UEBridge.SafeGetProperty(ab, "InteractibleActor")
  end
  if ok_c and cancelled == true then
    -- Do not auto-apply report on voluntary abort/menu close; keep link cached for Pause->Unstuck rescue.
    ModLog.Debug("AccidentFixes (ACC-02) GA_GiveAccidentReport cancelled; link preserved for manual rescue if needed.")
    return
  end
  if UEBridge.IsValidObject(npc) then
    local npc_id = UEBridge.GetFullNameSafe(npc)
    PatrolRules.mark_accident_report_given(state, npc_id, UEBridge.now_sec())
  end
end

-- ACC-02 host rescue fallback: call GiveAccidentReportToDriver on nearest/cached BP_AccidentSite_C.
function AccidentFixes.trigger_report_rescue()
  if not mod_cfg or not mod_cfg.AccidentFixes.Enabled or not mod_cfg.AccidentFixes.PreserveAccidentReportLink then
    return
  end
  if not next(state.npc_to_site or {}) then
    ModLog.Debug("AccidentFixes (ACC-02) report rescue skipped on Pause->Unstuck: no pending cached accident driver.")
    return
  end
  local allowed, role, deny_reason = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  if not allowed or not UEBridge.HasServerAuthority() then
    ModLog.Once("acc02_guest_skip", "INFO", "AccidentFixes report rescue requires server authority (" .. tostring(deny_reason) .. ", role=" .. tostring(role) .. ").")
    return
  end

  local now = UEBridge.now_sec()
  local nearest_site_id, nearest_site_obj = find_nearest_accident_site(nil)
  local decision = PatrolRules.plan_accident_report_rescue(state, {
    is_host = true,
    nearest_site_id = nearest_site_id,
  }, now, mod_cfg.AccidentFixes)

  if not decision.should_rescue then
    ModLog.Info("AccidentFixes (ACC-02) report rescue skipped: " .. tostring(decision.reason))
    return
  end

  local npc_entry = decision.npc_id and npc_refs[decision.npc_id] or nil
  local npc_obj = npc_entry and npc_entry.obj or nil
  local site_obj = (decision.site_id and site_refs[decision.site_id]) or nearest_site_obj

  if not UEBridge.IsValidObject(site_obj) or not UEBridge.IsValidObject(npc_obj) then
    ModLog.Warn("AccidentFixes (ACC-02) cached accident site or driver is no longer valid.")
    return
  end

  local invoked = UEBridge.SafeInvoke(site_obj, "GiveAccidentReportToDriver", npc_obj) == true
  if not invoked then
    invoked = UEBridge.SafeInvoke(site_obj, "GaveAccidentReport", npc_obj) == true
  end
  -- Fallback: apply GE_ReceivedAccidentReport_C directly to the cached driver's ASC when direct site methods are unavailable.
  if not invoked then
    local ok_asc, asc = UEBridge.SafeInvoke(npc_obj, "GetAbilitySystemComponent")
    if not ok_asc or not UEBridge.IsValidObject(asc) then
      asc = UEBridge.SafeGetProperty(npc_obj, "PsAbilitySystemComponent")
    end
    if not UEBridge.IsValidObject(asc) then
      asc = UEBridge.SafeGetProperty(npc_obj, "AbilitySystemComponent")
    end
    if UEBridge.IsValidObject(asc) then
      local ok_ge, ge_cls = pcall(StaticFindObject, "/Game/Core/Game/Abilities/Effects/NPC/States/GE_ReceivedAccidentReport.GE_ReceivedAccidentReport_C")
      if ok_ge and UEBridge.IsValidObject(ge_cls) then
        local ok_ctx, ctx_handle = UEBridge.SafeInvoke(asc, "MakeEffectContext")
        if ok_ctx and ctx_handle ~= nil then
          invoked = UEBridge.SafeInvoke(asc, "BP_ApplyGameplayEffectToSelf", ge_cls, 1.0, ctx_handle) == true
        end
      end
    end
  end

  if invoked then
    PatrolRules.mark_accident_report_rescued(state, decision.npc_id, now)
    ModLog.Info(string.format("AccidentFixes (ACC-02) rescued accident report handover for %s.", tostring(decision.npc_id)))
  else
    ModLog.Warn("AccidentFixes (ACC-02) could not invoke GiveAccidentReportToDriver on BP_AccidentSite_C.")
  end
end

-- ACC-07 / WNT-02: Snapshot and restore original wanted/stolen status across traffic accidents.
local function read_vehicle_driver(veh)
  if not UEBridge.IsValidObject(veh) then
    return nil
  end
  local ok_d, drv = UEBridge.SafeInvoke(veh, "GetDriver")
  if ok_d and UEBridge.IsValidObject(drv) then
    return drv
  end
  local ok_a, any_drv = UEBridge.SafeInvoke(veh, "GetDriverAnySeat")
  if ok_a and UEBridge.IsValidObject(any_drv) then
    return any_drv
  end
  return nil
end

local function read_driver_warrant(driver)
  if not UEBridge.IsValidObject(driver) then
    return false, nil
  end
  local pcomp = UEBridge.SafeGetProperty(driver, "PersonaDataComponent")
  if not UEBridge.IsValidObject(pcomp) then
    local ok_g, c = UEBridge.SafeInvoke(driver, "GetPersonaDataComponent")
    if ok_g and UEBridge.IsValidObject(c) then
      pcomp = c
    end
  end
  if not UEBridge.IsValidObject(pcomp) then
    return false, nil
  end
  local ok_dyn, dyn = UEBridge.SafeInvoke(pcomp, "GetDynamicPersonaData")
  if ok_dyn and dyn ~= nil then
    local ok_w, bw = pcall(function()
      return dyn.bHasOpenWarrant
    end)
    if ok_w and bw == true then
      return true, pcomp
    end
  end
  return false, pcomp
end

local function is_vehicle_in_wanted_registry(veh)
  if not UEBridge.IsValidObject(veh) then
    return false
  end
  local gs = UEBridge.GetGameState()
  if not UEBridge.IsValidObject(gs) then
    return false
  end
  local reg = UEBridge.SafeGetProperty(gs, "WantedVehicleRegistryComponent")
  if not UEBridge.IsValidObject(reg) then
    local ok_r, r = UEBridge.SafeInvoke(gs, "GetWantedVehicleRegistryComponent")
    if ok_r and UEBridge.IsValidObject(r) then
      reg = r
    end
  end
  if not UEBridge.IsValidObject(reg) then
    return false
  end
  local out_data = {}
  local ok_f, found = UEBridge.SafeInvoke(reg, "FindWantedEntry", veh, out_data)
  if ok_f and found == true then
    return true
  end
  return false
end

local function snapshot_vehicle_wanted_status(veh, force_registry_flag)
  if not mod_cfg or not mod_cfg.AccidentFixes.Enabled or not mod_cfg.AccidentFixes.PreserveWantedStatusAcrossAccidents then
    return
  end
  if not UEBridge.IsValidObject(veh) then
    return
  end
  local veh_id = UEBridge.GetFullNameSafe(veh)
  local stolen, ok_st = UEBridge.SafeGetProperty(veh, "bIsReportedStolen")
  local in_registry = (force_registry_flag == true) or is_vehicle_in_wanted_registry(veh)
  local driver = read_vehicle_driver(veh)
  local has_warrant = read_driver_warrant(driver)
  PatrolRules.record_vehicle_wanted_snapshot(wanted_state, veh_id, {
    is_reported_stolen = (ok_st and stolen == true),
    in_wanted_registry = in_registry,
    driver_has_open_warrant = has_warrant,
  }, UEBridge.now_sec())
end

local function snapshot_wanted_registry(reg_comp)
  if not UEBridge.IsValidObject(reg_comp) then
    return
  end
  local arr, ok_a = UEBridge.SafeGetProperty(reg_comp, "WantedVehicles")
  if not ok_a or arr == nil then
    return
  end
  pcall(function()
    local n = (arr.GetArrayNum ~= nil) and arr:GetArrayNum() or #arr
    if type(n) == "number" then
      for i = 1, math.min(n, 32) do
        local entry = arr[i]
        if entry ~= nil then
          local veh = UEBridge.IsValidObject(entry) and entry or entry.WantedVehicle
          if UEBridge.IsValidObject(veh) then
            snapshot_vehicle_wanted_status(veh, true)
          end
        end
      end
    end
  end)
end

local function restore_vehicle_wanted_after_accident(veh)
  if not mod_cfg or not mod_cfg.AccidentFixes.Enabled or not mod_cfg.AccidentFixes.PreserveWantedStatusAcrossAccidents then
    return
  end
  if not UEBridge.CanRunModule("HostAuthoritative", mod_cfg) or not UEBridge.HasServerAuthority() then
    return
  end
  if not UEBridge.IsValidObject(veh) then
    return
  end
  local veh_id = UEBridge.GetFullNameSafe(veh)
  local cur_stolen = UEBridge.SafeGetProperty(veh, "bIsReportedStolen") == true
  local driver = read_vehicle_driver(veh)
  local cur_warrant, pcomp = read_driver_warrant(driver)

  local dec = PatrolRules.evaluate_wanted_status_after_accident(wanted_state, veh_id, {
    is_host = true,
    current_is_reported_stolen = cur_stolen,
    current_driver_has_warrant = cur_warrant,
  }, UEBridge.now_sec(), mod_cfg.AccidentFixes)

  if not dec.should_restore then
    return
  end

  local restored_any = false
  if dec.restore_stolen then
    if UEBridge.SafeSetProperty(veh, "bIsReportedStolen", true) then
      restored_any = true
    end
  end
  if dec.restore_warrant and UEBridge.IsValidObject(pcomp) then
    local ok_dyn, dyn = UEBridge.SafeInvoke(pcomp, "GetDynamicPersonaData")
    if ok_dyn and dyn ~= nil then
      local ok_set = pcall(function()
        dyn.bHasOpenWarrant = true
      end)
      if ok_set then
        UEBridge.SafeInvoke(pcomp, "OnDynamicPersonaDataChanged")
        restored_any = true
      end
    end
  end
  if restored_any then
    ModLog.Info(string.format(
      "AccidentFixes (ACC-07) preserved original wanted/stolen status after accident on %s (stolen=%s, warrant=%s).",
      tostring(veh_id),
      tostring(dec.restore_stolen),
      tostring(dec.restore_warrant)
    ))
  end
end

function AccidentFixes.init(cfg)
  mod_cfg = cfg
  state = PatrolRules.create_accident_fix_state()
  wanted_state = PatrolRules.create_accident_wanted_state()
  tracked_sites = {}
  tracked_site_count = 0
  npc_refs = {}
  site_refs = {}
  vanilla_winch_distances = {}

  local sec = cfg.AccidentFixes
  if not sec.Enabled then
    ModLog.Debug("AccidentFixes disabled in config.ini.")
    return
  end

  UEBridge.SafeNotifyOnNewObject(ACCIDENT_SITE_CLASS_PATH, register_accident_site)

  UEBridge.SafeRegisterHook("ACC01.CallTowBase", CALL_TOW_BASE_HOOKS, on_call_tow_base)
  UEBridge.SafeRegisterHook("ACC01.WinchEnable", WINCH_ENABLE_HOOKS, on_winch_enable)
  UEBridge.SafeRegisterHook("ACC02.TowCrashedCar", TOW_CRASHED_CAR_HOOKS, on_tow_crashed_car)
  UEBridge.SafeRegisterHook("ACC02.GiveReport", GIVE_REPORT_START_HOOKS, on_give_report_start)
  UEBridge.SafeRegisterHook("ACC02.GiveReportEnd", GIVE_REPORT_END_HOOKS, on_give_report_end)

  if sec.PreserveWantedStatusAcrossAccidents then
    UEBridge.SafeRegisterHook("ACC07.WantedRegRep", WANTED_VEHICLE_REP_HOOKS, nil, function(self_ctx)
      snapshot_wanted_registry(self_ctx and self_ctx:get() or nil)
    end)
    UEBridge.SafeRegisterHook("ACC07.WantedRegUpd", WANTED_VEHICLE_UPD_HOOKS, nil, function(self_ctx)
      snapshot_wanted_registry(self_ctx and self_ctx:get() or nil)
    end)
    UEBridge.SafeRegisterHook("ACC07.PullOverSnapshot", PULLOVER_SNAPSHOT_HOOKS, function(_, veh_param)
      if veh_param ~= nil then
        local ok_v, v = pcall(function()
          return veh_param:get()
        end)
        if ok_v and UEBridge.IsValidObject(v) then
          snapshot_vehicle_wanted_status(v, false)
        end
      end
    end)
    UEBridge.SafeRegisterHook("ACC07.TrafficAccidentState", ACCIDENT_STATE_CHANGED_HOOKS, function(_, veh_param)
      if veh_param ~= nil then
        local ok_v, v = pcall(function()
          return veh_param:get()
        end)
        if ok_v and UEBridge.IsValidObject(v) then
          snapshot_vehicle_wanted_status(v, false)
        end
      end
    end, function(_, veh_param)
      if veh_param ~= nil then
        local ok_v, v = pcall(function()
          return veh_param:get()
        end)
        if ok_v and UEBridge.IsValidObject(v) then
          restore_vehicle_wanted_after_accident(v)
          UEBridge.SafeExecuteWithDelay(math.floor(250), function()
            restore_vehicle_wanted_after_accident(v)
          end)
        end
      end
    end)
  end

  UEBridge.RegisterNativeUnstuckHandler("AccidentFixes.ReportRescue", AccidentFixes.trigger_report_rescue)
end

return AccidentFixes
