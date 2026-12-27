-- AI-02 / ACC-01 / QOL-02: Backup Service Vehicle Unstuck (HostAuthoritative).
-- Tracks BP_TowTruck_C, BP_ArrestTransport_C, and BP_Ambulance_C exclusively via NotifyOnNewObject
-- and ability hooks (zero FindAllOf scans). Auto-unstuck is opt-in (false by default) with
-- active-intervention safeguards; Alt+F11 targets only the nearest stalled/tracked service unit.
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local BackupUnstuck = {}

local mod_cfg = nil
local state = PatrolRules.create_backup_unstuck_state()
local tracked_refs = {}
local active_intervention_until = {}

local SERVICE_CLASSES = {
  { kind = "TowTruck", path = "/Game/Core/Game/Vehicles/NPV/BP_TowTruck.BP_TowTruck_C" },
  { kind = "ArrestTransport", path = "/Game/Core/Game/Vehicles/NPV/BP_ArrestTransport.BP_ArrestTransport_C" },
  { kind = "Ambulance", path = "/Game/Core/Game/Vehicles/NPV/BP_Ambulance.BP_Ambulance_C" },
}

local TOW_CALL_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/CallingTowTruck/GA_CallTow_Base.GA_CallTow_Base_C:HandleTowCallFinished",
  "Function /Game/Core/Game/Abilities/Actions/CallingTowTruck/GA_CallTow_Base.GA_CallTow_Base_C:HandleTowCallFinished",
}

local ARREST_EXIT_HOOKS = {
  "/Game/Core/Game/Abilities/NPC/ArrestBackup/GA_ExitCarAndArrestNpc.GA_ExitCarAndArrestNpc_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/NPC/ArrestBackup/GA_ExitCarAndArrestNpc.GA_ExitCarAndArrestNpc_C:K2_ActivateAbility",
}

local ARREST_RETURN_HOOKS = {
  "/Game/Core/Game/Abilities/NPC/ArrestBackup/GA_ReturnToArrestTransport.GA_ReturnToArrestTransport_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/NPC/ArrestBackup/GA_ReturnToArrestTransport.GA_ReturnToArrestTransport_C:K2_ActivateAbility",
}

local DESPAWN_HOOKS = {
  { id = "AI02.TowDespawn", paths = { "/Game/Core/Game/Vehicles/NPV/BP_TowTruck.BP_TowTruck_C:HandleOnVehicleDespawned" } },
  { id = "AI02.ArrestDespawn", paths = { "/Game/Core/Game/Vehicles/NPV/BP_ArrestTransport.BP_ArrestTransport_C:HandleOnVehicleDespawned" } },
  { id = "AI02.AmbulanceDespawn", paths = { "/Game/Core/Game/Vehicles/NPV/BP_Ambulance.BP_Ambulance_C:HandleOnVehicleDespawned" } },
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

local function read_local_player_pos()
  local ch = UEBridge.GetLocalPlayerCharacter()
  return read_actor_pos(ch)
end

local function register_service_vehicle(vehicle, kind)
  if not UEBridge.IsValidObject(vehicle) then
    return nil
  end
  local id = UEBridge.GetFullNameSafe(vehicle)
  if id == "<invalid>" or id == "<unknown>" or id:find("Default__", 1, true) then
    return nil
  end
  tracked_refs[id] = { obj = vehicle, kind = kind }
  local pos = read_actor_pos(vehicle)
  PatrolRules.track_service_vehicle(state, id, kind, pos, UEBridge.now_sec())
  ModLog.Debug(string.format("BackupUnstuck tracking %s (%s).", kind, id))
  return id
end

local function unregister_service_vehicle(vehicle)
  if not UEBridge.IsValidObject(vehicle) then
    return
  end
  local id = UEBridge.GetFullNameSafe(vehicle)
  tracked_refs[id] = nil
  active_intervention_until[id] = nil
  PatrolRules.untrack_service_vehicle(state, id)
end

-- Active-intervention guard: returns true if tow truck has a towed vehicle or unit is mid-pickup.
local function check_active_intervention(id, ref, now)
  local vehicle = ref and ref.obj
  if not UEBridge.IsValidObject(vehicle) then
    return false, false
  end
  local has_towed = false
  if ref.kind == "TowTruck" then
    local ok_tow, towed_actor = UEBridge.SafeInvoke(vehicle, "GetTowedVehicleActor")
    if ok_tow and UEBridge.IsValidObject(towed_actor) then
      has_towed = true
    end
  end
  local in_pickup = (active_intervention_until[id] ~= nil) and (now <= active_intervention_until[id])
  return has_towed, in_pickup
end

local function apply_vehicle_recovery(id, ref, action, reason)
  if not UEBridge.HasServerAuthority() then
    ModLog.Once("bu_non_auth", "DEBUG", "BackupUnstuck skipped vehicle mutation without server authority (prevents Coop ghost units).")
    return false
  end
  local vehicle = ref and ref.obj
  if not UEBridge.IsValidObject(vehicle) then
    tracked_refs[id] = nil
    active_intervention_until[id] = nil
    PatrolRules.untrack_service_vehicle(state, id)
    return false
  end

  local ok = false
  if action == "nudge" then
    local pos = read_actor_pos(vehicle)
    if pos then
      local lifted = { X = pos.x, Y = pos.y, Z = pos.z + 65.0 }
      local ok_set, moved = UEBridge.SafeInvoke(vehicle, "K2_SetActorLocation", lifted, false, {}, true)
      ok = ok_set and moved == true
    end
    if not ok then
      ok = UEBridge.SafeInvoke(vehicle, "ResetVehicle")
    end
  elseif action == "reset_vehicle" then
    ok = UEBridge.SafeInvoke(vehicle, "ResetVehicle")
    if not ok then
      local pos = read_actor_pos(vehicle)
      if pos then
        local ok_set, moved = UEBridge.SafeInvoke(vehicle, "K2_SetActorLocation", { X = pos.x, Y = pos.y, Z = pos.z + 80.0 }, false, {}, true)
        ok = ok_set and moved == true
      end
    end
  elseif action == "force_resolve" then
    ok = UEBridge.SafeInvoke(vehicle, "ResetVehicle")
    if not ok then
      ok = UEBridge.SafeInvoke(vehicle, "HandleOnVehicleDespawned")
    end
    if not ok then
      ok = UEBridge.SafeInvoke(vehicle, "K2_DestroyActor")
    end
    if ok then
      tracked_refs[id] = nil
      active_intervention_until[id] = nil
      PatrolRules.untrack_service_vehicle(state, id)
    end
  end

  ModLog.Info(string.format(
    "BackupUnstuck applied '%s' on %s (%s) [reason=%s, ok=%s].",
    tostring(action),
    tostring(ref.kind),
    tostring(id),
    tostring(reason),
    tostring(ok)
  ))
  return ok
end

local function run_watchdog_step()
  if not mod_cfg or not mod_cfg.BackupUnstuck.Enabled or not mod_cfg.BackupUnstuck.AutoUnstuckStalledService then
    return
  end
  local allowed = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  if not allowed then
    return
  end
  local is_host = true
  local now = UEBridge.now_sec()
  local sec = mod_cfg.BackupUnstuck
  local player_pos = read_local_player_pos()

  for id, ref in pairs(tracked_refs) do
    if not UEBridge.IsValidObject(ref.obj) then
      tracked_refs[id] = nil
      active_intervention_until[id] = nil
      PatrolRules.untrack_service_vehicle(state, id)
    else
      local pos = read_actor_pos(ref.obj)
      local has_towed, in_pickup = check_active_intervention(id, ref, now)
      local decision = PatrolRules.evaluate_stalled_service_vehicle(state, id, pos, {
        is_host = is_host,
        has_towed_vehicle = has_towed,
        in_active_intervention = in_pickup,
        player_pos = player_pos,
      }, now, sec)
      if decision.should_act then
        local recovered = apply_vehicle_recovery(id, ref, decision.action, decision.reason)
        if recovered then
          PatrolRules.mark_backup_action(state, id, now, false)
        end
      end
    end
  end
end

function BackupUnstuck.trigger_manual_unstuck()
  if not mod_cfg or not mod_cfg.BackupUnstuck.Enabled then
    return
  end
  local allowed, role, deny_reason = UEBridge.CanRunModule("HostAuthoritative", mod_cfg)
  if not allowed then
    ModLog.Once("bu_guest_skip", "INFO", "BackupUnstuck requires Solo or Coop Host (" .. tostring(deny_reason) .. ", role=" .. role .. ").")
    return
  end

  local positions = {}
  for id, ref in pairs(tracked_refs) do
    if not UEBridge.IsValidObject(ref.obj) then
      tracked_refs[id] = nil
      active_intervention_until[id] = nil
      PatrolRules.untrack_service_vehicle(state, id)
    else
      positions[id] = read_actor_pos(ref.obj)
    end
  end

  local now = UEBridge.now_sec()
  local sec = mod_cfg.BackupUnstuck
  local player_pos = read_local_player_pos()
  local decision = PatrolRules.plan_manual_backup_unstuck(state, {
    is_host = true,
    player_pos = player_pos,
    positions = positions,
  }, now, sec)

  if not decision.should_act or not decision.target_id then
    ModLog.Info("BackupUnstuck manual request skipped: " .. tostring(decision.reason))
    return
  end

  local ref = tracked_refs[decision.target_id]
  if not ref then
    ModLog.Info("BackupUnstuck manual target no longer valid.")
    return
  end

  local recovered = apply_vehicle_recovery(decision.target_id, ref, decision.action, decision.reason)
  if recovered then
    PatrolRules.mark_backup_action(state, decision.target_id, now, true)
    ModLog.Info(string.format(
      "BackupUnstuck manual recovery succeeded on %s (action=%s, dist=%.0fcm).",
      tostring(ref.kind),
      tostring(decision.action),
      tonumber(decision.target_distance_cm) or 0
    ))
  else
    ModLog.Warn(string.format("BackupUnstuck manual recovery failed on %s (%s).", tostring(ref.kind), tostring(decision.target_id)))
  end
end

function BackupUnstuck.init(cfg)
  mod_cfg = cfg
  state = PatrolRules.create_backup_unstuck_state()
  tracked_refs = {}
  active_intervention_until = {}

  local sec = cfg.BackupUnstuck
  if not sec.Enabled then
    ModLog.Debug("BackupUnstuck disabled in config.ini.")
    return
  end

  for _, spec in ipairs(SERVICE_CLASSES) do
    UEBridge.SafeNotifyOnNewObject(spec.path, function(obj)
      register_service_vehicle(obj, spec.kind)
    end)
  end

  for _, dh in ipairs(DESPAWN_HOOKS) do
    UEBridge.SafeRegisterHook(dh.id, dh.paths, function(self_ctx)
      unregister_service_vehicle(self_ctx:get())
    end)
  end

  UEBridge.SafeRegisterHook("AI02.TowCallFinished", TOW_CALL_HOOKS, function()
    ModLog.Debug("GA_CallTow_Base:HandleTowCallFinished observed.")
  end)

  UEBridge.SafeRegisterHook("AI02.ArrestExit", ARREST_EXIT_HOOKS, function(self_ctx)
    local ab = self_ctx:get()
    if UEBridge.IsValidObject(ab) then
      local veh = UEBridge.SafeGetProperty(ab, "ArrestTransportVehicle")
      if UEBridge.IsValidObject(veh) then
        local id = register_service_vehicle(veh, "ArrestTransport")
        if id then
          active_intervention_until[id] = UEBridge.now_sec() + 90.0
        end
      end
    end
  end)

  UEBridge.SafeRegisterHook("AI02.ArrestReturn", ARREST_RETURN_HOOKS, function(self_ctx)
    local ab = self_ctx:get()
    if UEBridge.IsValidObject(ab) then
      local veh = UEBridge.SafeGetProperty(ab, "ArrestTransportVehicle")
      if UEBridge.IsValidObject(veh) then
        local id = register_service_vehicle(veh, "ArrestTransport")
        if id then
          active_intervention_until[id] = UEBridge.now_sec() + 45.0
        end
      end
    end
  end)

  UEBridge.RegisterNativeUnstuckHandler("BackupUnstuck.Recover", BackupUnstuck.trigger_manual_unstuck)

  if sec.AutoUnstuckStalledService then
    local interval_ms = math.max(1000, math.floor(sec.WatchIntervalSec * 1000))
    UEBridge.StartLoop("BackupUnstuck.Watchdog", interval_ms, run_watchdog_step)
  end
end

return BackupUnstuck
