-- MP-04: Precinct Door Fix & Border Door/Barrier Coop Resync (Hybrid).
-- Verified against BP_AutoOpenDoor_Precinct.uasset, BP_Precinct.uasset, BP_InspectionBooth.uasset,
-- and BP_BoomBarrier.uasset (coop-mp-audit.md):
--   * BP_AutoOpenDoor_Precinct_C is local (no OnRep_bIsDoorOpen / Multicast_PlayOpenDoorAnimation).
--   * Interior streaming is initiated by BP_Precinct_C:Multicast_StartStreamingInterior -> BP_StartStreamingInterior.
--   * CRITICAL SAFETY (fall-through-map prevention): NEVER opens a precinct door unless
--     WaitForLevels / LevelStreamingTrigger positively confirms interior streaming levels are loaded.
--   * Border DLC Scan extensions: BP_InspectionBooth_C (OnRep_bIsDoorOpen) and BP_BoomBarrier_C (OnRep_IsOpen / OnRep_IsBoomDestroyed).
-- Zero FindAllOf scans, zero ReceiveTick hooks.
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local PrecinctDoorFix = {}

local mod_cfg = nil
local state = PatrolRules.create_precinct_door_state()
local cell_state = PatrolRules.create_holding_cell_state()
local patched_cell_balancing = setmetatable({}, { __mode = "k" })
local tracked_doors = {}
local tracked_count = 0
local tracked_precincts = {}
local tracked_precinct_count = 0
local tracked_booths = {}
local tracked_booth_count = 0
local tracked_barriers = {}
local tracked_barrier_count = 0

local MAX_TRACKED_DOORS = 64
local MAX_TRACKED_PRECINCTS = 16
local MAX_TRACKED_BORDER_OBJECTS = 32
local MANUAL_DOOR_MAX_DISTANCE_CM = 500.0

local DOOR_CLASS_PATH = "/Game/Core/Game/Level/BP_AutoOpenDoor_Precinct.BP_AutoOpenDoor_Precinct_C"
local PRECINCT_CLASS_PATH = "/Game/Core/Game/Shift/BP_Precinct.BP_Precinct_C"
local INSPECTION_BOOTH_CLASS_PATH = "/Game/DLC/Scan/Game/InspectionBooth/BP_InspectionBooth.BP_InspectionBooth_C"
local BOOM_BARRIER_CLASS_PATH = "/Game/DLC/Scan/Game/BoomBarriers/BP_BoomBarrier.BP_BoomBarrier_C"

local DOOR_ENTER_HOOKS = {
  "/Game/Core/Game/Level/BP_AutoOpenDoor_Precinct.BP_AutoOpenDoor_Precinct_C:HandleActorEnteredDoorArea",
  "Function /Game/Core/Game/Level/BP_AutoOpenDoor_Precinct.BP_AutoOpenDoor_Precinct_C:HandleActorEnteredDoorArea",
}

local DOOR_EXIT_HOOKS = {
  "/Game/Core/Game/Level/BP_AutoOpenDoor_Precinct.BP_AutoOpenDoor_Precinct_C:HandleActorExitedDoorArea",
  "Function /Game/Core/Game/Level/BP_AutoOpenDoor_Precinct.BP_AutoOpenDoor_Precinct_C:HandleActorExitedDoorArea",
}

local DOOR_ENDPLAY_HOOKS = {
  "/Game/Core/Game/Level/BP_AutoOpenDoor_Precinct.BP_AutoOpenDoor_Precinct_C:ReceiveEndPlay",
  "Function /Game/Core/Game/Level/BP_AutoOpenDoor_Precinct.BP_AutoOpenDoor_Precinct_C:ReceiveEndPlay",
}

local PRECINCT_MULTICAST_STREAM_HOOKS = {
  "/Script/Boston.Precinct:Multicast_StartStreamingInterior",
  "Function /Script/Boston.Precinct:Multicast_StartStreamingInterior",
  "/Game/Core/Game/Shift/BP_Precinct.BP_Precinct_C:Multicast_StartStreamingInterior",
}

local PRECINCT_BP_STREAM_HOOKS = {
  "/Game/Core/Game/Shift/BP_Precinct.BP_Precinct_C:BP_StartStreamingInterior",
  "Function /Game/Core/Game/Shift/BP_Precinct.BP_Precinct_C:BP_StartStreamingInterior",
}

local BOOTH_REP_DOOR_HOOKS = {
  "/Script/Boston.InspectionBooth:OnRep_bIsDoorOpen",
  "Function /Script/Boston.InspectionBooth:OnRep_bIsDoorOpen",
  "/Game/DLC/Scan/Game/InspectionBooth/BP_InspectionBooth.BP_InspectionBooth_C:OnRep_bIsDoorOpen",
}

local BARRIER_REP_OPEN_HOOKS = {
  "/Script/Boston.BoomBarrier:OnRep_IsOpen",
  "Function /Script/Boston.BoomBarrier:OnRep_IsOpen",
  "/Game/DLC/Scan/Game/BoomBarriers/BP_BoomBarrier.BP_BoomBarrier_C:OnRep_IsOpen",
}

local BARRIER_REP_DESTROYED_HOOKS = {
  "/Script/Boston.BoomBarrier:OnRep_IsBoomDestroyed",
  "Function /Script/Boston.BoomBarrier:OnRep_IsBoomDestroyed",
  "/Game/DLC/Scan/Game/BoomBarriers/BP_BoomBarrier.BP_BoomBarrier_C:OnRep_IsBoomDestroyed",
}

local HOLDING_CELL_CAN_INTERACT_HOOKS = {
  "/Game/Core/Game/Abilities/Base/GA_InteractHoldingCell.GA_InteractHoldingCell_C:CanInteractWith",
  "Function /Game/Core/Game/Abilities/Base/GA_InteractHoldingCell.GA_InteractHoldingCell_C:CanInteractWith",
}

local HOLDING_CELL_ACTIVATE_HOOKS = {
  "/Game/Core/Game/Abilities/Base/GA_InteractHoldingCell.GA_InteractHoldingCell_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Base/GA_InteractHoldingCell.GA_InteractHoldingCell_C:K2_ActivateAbility",
}

local HOLDING_CELL_FLOW_HOOKS = {
  "/Script/Boston.HoldingCellsComponent:HandleGameFlowStateChanged",
  "Function /Script/Boston.HoldingCellsComponent:HandleGameFlowStateChanged",
}

local HOLDING_CELL_SHIFT_RESET_HOOKS = {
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

local function distance_3d(a, b)
  if not a or not b then
    return math.huge
  end
  local dx = a.x - b.x
  local dy = a.y - b.y
  local dz = a.z - b.z
  return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local function prune_map(map_tbl, max_size, on_remove)
  local oldest_id = nil
  local oldest_at = math.huge
  local count = 0
  for id, ref in pairs(map_tbl) do
    if not UEBridge.IsValidObject(ref.obj) then
      map_tbl[id] = nil
      if on_remove then
        on_remove(id)
      end
    else
      count = count + 1
      if ref.tracked_at < oldest_at then
        oldest_at = ref.tracked_at
        oldest_id = id
      end
    end
  end
  if count > max_size and oldest_id then
    map_tbl[oldest_id] = nil
    if on_remove then
      on_remove(oldest_id)
    end
    count = count - 1
  end
  return count
end

local function register_door(door)
  if not UEBridge.IsValidObject(door) then
    return nil
  end
  local id = UEBridge.GetFullNameSafe(door)
  if id == "<invalid>" or id == "<unknown>" or id:find("Default__", 1, true) then
    return nil
  end
  if not tracked_doors[id] then
    if tracked_count >= MAX_TRACKED_DOORS then
      tracked_count = prune_map(tracked_doors, MAX_TRACKED_DOORS, function(rem_id)
        PatrolRules.untrack_precinct_door(state, rem_id)
      end)
    end
    local now = UEBridge.now_sec()
    tracked_doors[id] = { obj = door, tracked_at = now }
    tracked_count = tracked_count + 1
    PatrolRules.track_precinct_door(state, id, now)
    ModLog.Debug("PrecinctDoorFix tracking door: " .. id)
  else
    tracked_doors[id].obj = door
  end
  return id
end

local function unregister_door(door)
  if not UEBridge.IsValidObject(door) then
    return
  end
  local id = UEBridge.GetFullNameSafe(door)
  if tracked_doors[id] then
    tracked_doors[id] = nil
    tracked_count = math.max(0, tracked_count - 1)
  end
  PatrolRules.untrack_precinct_door(state, id)
end

local function register_precinct(precinct)
  if not UEBridge.IsValidObject(precinct) then
    return nil
  end
  local id = UEBridge.GetFullNameSafe(precinct)
  if id == "<invalid>" or id == "<unknown>" or id:find("Default__", 1, true) then
    return nil
  end
  if not tracked_precincts[id] then
    if tracked_precinct_count >= MAX_TRACKED_PRECINCTS then
      tracked_precinct_count = prune_map(tracked_precincts, MAX_TRACKED_PRECINCTS)
    end
    tracked_precincts[id] = { obj = precinct, tracked_at = UEBridge.now_sec() }
    tracked_precinct_count = tracked_precinct_count + 1
  else
    tracked_precincts[id].obj = precinct
  end
  return id
end

local function register_booth(booth)
  if not UEBridge.IsValidObject(booth) then
    return nil
  end
  local id = UEBridge.GetFullNameSafe(booth)
  if id == "<invalid>" or id == "<unknown>" or id:find("Default__", 1, true) then
    return nil
  end
  if not tracked_booths[id] then
    if tracked_booth_count >= MAX_TRACKED_BORDER_OBJECTS then
      tracked_booth_count = prune_map(tracked_booths, MAX_TRACKED_BORDER_OBJECTS)
    end
    tracked_booths[id] = { obj = booth, tracked_at = UEBridge.now_sec() }
    tracked_booth_count = tracked_booth_count + 1
  else
    tracked_booths[id].obj = booth
  end
  return id
end

local function register_barrier(barrier)
  if not UEBridge.IsValidObject(barrier) then
    return nil
  end
  local id = UEBridge.GetFullNameSafe(barrier)
  if id == "<invalid>" or id == "<unknown>" or id:find("Default__", 1, true) then
    return nil
  end
  if not tracked_barriers[id] then
    if tracked_barrier_count >= MAX_TRACKED_BORDER_OBJECTS then
      tracked_barrier_count = prune_map(tracked_barriers, MAX_TRACKED_BORDER_OBJECTS)
    end
    tracked_barriers[id] = { obj = barrier, tracked_at = UEBridge.now_sec() }
    tracked_barrier_count = tracked_barrier_count + 1
  else
    tracked_barriers[id].obj = barrier
  end
  return id
end

local function find_nearest_precinct(ref_pos)
  local best_obj = nil
  local best_dist = math.huge
  for id, ref in pairs(tracked_precincts) do
    if not UEBridge.IsValidObject(ref.obj) then
      tracked_precincts[id] = nil
      tracked_precinct_count = math.max(0, tracked_precinct_count - 1)
    else
      local ppos = read_actor_pos(ref.obj)
      local d = (ref_pos and ppos) and distance_3d(ref_pos, ppos) or 0.0
      if d < best_dist then
        best_dist = d
        best_obj = ref.obj
      end
    end
  end
  if not UEBridge.IsValidObject(best_obj) then
    local fallback = UEBridge.FindFirstCached("BP_Precinct_C")
    if UEBridge.IsValidObject(fallback) then
      register_precinct(fallback)
      best_obj = fallback
    end
  end
  return best_obj
end

-- Strictly fail-closed streaming verification: returns true ONLY when WaitForLevels or
-- LevelStreamingTrigger positively confirms that interior levels are loaded.
local function are_interior_levels_loaded(door, id)
  if not UEBridge.IsValidObject(door) then
    return false
  end

  local wfl = UEBridge.SafeGetProperty(door, "WaitForLevels")
  if UEBridge.IsValidObject(wfl) then
    local ok_req, req_loaded = UEBridge.SafeInvoke(wfl, "AreAllRequiredLevelsLoaded")
    if ok_req and type(req_loaded) == "boolean" then
      if req_loaded == true then
        return true
      end
      ModLog.Once(
        "mp04_not_loaded:" .. tostring(id),
        "WARN",
        "PrecinctDoorFix refused to open door (" .. tostring(id) .. "): WaitForLevels:AreAllRequiredLevelsLoaded == false (fail-closed)."
      )
      return false
    end

    local all_loaded, ok_all = UEBridge.SafeGetProperty(wfl, "AllLevelsAreLoaded")
    if ok_all and type(all_loaded) == "boolean" then
      if all_loaded == true then
        return true
      end
      ModLog.Once(
        "mp04_not_loaded:" .. tostring(id),
        "WARN",
        "PrecinctDoorFix refused to open door (" .. tostring(id) .. "): WaitForLevels.AllLevelsAreLoaded == false (fail-closed)."
      )
      return false
    end
  end

  local lst = UEBridge.SafeGetProperty(door, "LevelStreamingTrigger")
  if UEBridge.IsValidObject(lst) then
    local ok_rel, rel_loaded = UEBridge.SafeInvoke(lst, "AreRelevantLevelsLoaded")
    if ok_rel and type(rel_loaded) == "boolean" then
      if rel_loaded == true then
        return true
      end
      ModLog.Once(
        "mp04_not_loaded:" .. tostring(id),
        "WARN",
        "PrecinctDoorFix refused to open door (" .. tostring(id) .. "): LevelStreamingTrigger:AreRelevantLevelsLoaded == false (fail-closed)."
      )
      return false
    end
  end

  local ok_dreq, dreq_loaded = UEBridge.SafeInvoke(door, "AreAllRequiredLevelsLoaded")
  if ok_dreq and type(dreq_loaded) == "boolean" then
    return dreq_loaded == true
  end

  local door_all, ok_dall = UEBridge.SafeGetProperty(door, "AllLevelsAreLoaded")
  if ok_dall and type(door_all) == "boolean" then
    return door_all == true
  end

  ModLog.Once(
    "mp04_levels_unknown:" .. tostring(id),
    "WARN",
    "PrecinctDoorFix refused to open door (" .. tostring(id) .. "): interior streaming state unknown (fail-closed)."
  )
  return false
end

-- When interior levels are not loaded yet, do NOT open the door; instead request streaming on BP_Precinct_C.
local function try_kick_precinct_streaming(door_pos, dist_cm, now, manual_trigger, is_host)
  local retry_dec = PatrolRules.evaluate_precinct_streaming_retry(state, {
    levels_loaded = false,
    distance_cm = dist_cm,
    manual_trigger = manual_trigger == true,
    manual_max_distance_cm = MANUAL_DOOR_MAX_DISTANCE_CM,
    is_host = is_host == true,
  }, now, mod_cfg.PrecinctDoorFix)
  if not retry_dec.should_retry then
    return false
  end

  local precinct = find_nearest_precinct(door_pos)
  if not UEBridge.IsValidObject(precinct) then
    return false
  end

  local kicked = false
  if retry_dec.use_host_multicast then
    kicked = UEBridge.SafeInvoke(precinct, "Multicast_StartStreamingInterior") == true
  end
  if not kicked then
    kicked = UEBridge.SafeInvoke(precinct, "BP_StartStreamingInterior") == true
  end
  if kicked then
    PatrolRules.mark_precinct_streaming_retried(state, now)
    ModLog.Info(string.format(
      "PrecinctDoorFix kicked interior level streaming on %s (hostMulticast=%s); door stays fail-closed until WaitForLevels confirms.",
      UEBridge.GetFullNameSafe(precinct),
      tostring(retry_dec.use_host_multicast)
    ))
  end
  return kicked
end

local function read_door_opening_flag(door)
  local is_opening_val, ok_opening = UEBridge.SafeGetProperty(door, "bIsOpening")
  if ok_opening and type(is_opening_val) == "boolean" then
    return is_opening_val
  end
  return nil
end

-- BP_AutoOpenDoor_Precinct_C is local on each machine (OpenDoor / HandleActorEnteredDoorArea).
local function try_open_door_safely(door, id, reason)
  if not UEBridge.IsValidObject(door) then
    return false
  end
  -- Re-verify interior streaming level right before invoking OpenDoor (never bypass fail-closed guard).
  if not are_interior_levels_loaded(door, id) then
    return false
  end

  local opened = UEBridge.SafeInvoke(door, "OpenDoor") == true
  if not opened then
    local ch = UEBridge.GetLocalPlayerCharacter()
    if UEBridge.IsValidObject(ch) then
      opened = UEBridge.SafeInvoke(door, "HandleActorEnteredDoorArea", ch) == true
    end
  end

  if opened then
    ModLog.Info(string.format(
      "PrecinctDoorFix opened precinct door safely (%s, reason=%s).",
      tostring(id),
      tostring(reason)
    ))
  end
  return opened
end

local function evaluate_and_recover_door(door, id, player_pos, now, manual_trigger, host_allowed_override)
  if not UEBridge.IsValidObject(door) then
    return false, "invalid_door"
  end
  local door_pos = read_actor_pos(door)
  local dist_cm = distance_3d(player_pos, door_pos)
  local max_watch_dist = manual_trigger
    and MANUAL_DOOR_MAX_DISTANCE_CM
    or math.max(500.0, (mod_cfg.PrecinctDoorFix.TriggerDistanceCm or 350.0) * 2.0)
  if dist_cm > max_watch_dist then
    return false, "too_far"
  end

  local is_opening = read_door_opening_flag(door)
  local levels_loaded = are_interior_levels_loaded(door, id)
  local host_allowed = host_allowed_override
  if host_allowed == nil then
    host_allowed = UEBridge.CanRunModule("HostAuthoritative", mod_cfg) == true
  end

  if not levels_loaded then
    try_kick_precinct_streaming(door_pos, dist_cm, now, manual_trigger, host_allowed == true)
  end

  local decision = PatrolRules.evaluate_precinct_door_recovery(state, id, {
    levels_loaded = levels_loaded,
    is_opening = is_opening,
    distance_cm = dist_cm,
    manual_trigger = manual_trigger == true,
    manual_max_distance_cm = MANUAL_DOOR_MAX_DISTANCE_CM,
    is_host = host_allowed == true,
  }, now, mod_cfg.PrecinctDoorFix)

  if not decision.should_open then
    return false, decision.reason
  end

  local opened = try_open_door_safely(door, id, decision.reason)
  if opened then
    PatrolRules.mark_precinct_door_opened(state, id, now, manual_trigger == true)
    return true, decision.reason
  end
  return false, "invoke_failed"
end

-- Border DLC (Scan): BP_InspectionBooth_C replicated door resync.
local function sync_inspection_booth(booth, now)
  if not mod_cfg or not mod_cfg.PrecinctDoorFix.Enabled or not mod_cfg.PrecinctDoorFix.SupportBorderDoors then
    return false
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed or not UEBridge.IsValidObject(booth) then
    return false
  end
  local id = register_booth(booth)
  if not id then
    return false
  end
  local is_open_val, ok_open = UEBridge.SafeGetProperty(booth, "bIsDoorOpen")
  local decision = PatrolRules.evaluate_border_door_sync(state, id, {
    is_door_open = (ok_open and is_open_val == true),
  }, now, mod_cfg.PrecinctDoorFix)
  if not decision.should_sync then
    return false
  end

  local synced = UEBridge.SafeInvoke(booth, "BlueprintHandleDoorStateChanged") == true
  if not synced then
    synced = UEBridge.SafeInvoke(booth, "OpenDoor") == true
  end
  if synced then
    PatrolRules.mark_border_object_synced(state, id, now)
    ModLog.Info("PrecinctDoorFix resynced replicated BP_InspectionBooth_C door: " .. tostring(id))
  end
  return synced
end

-- Border DLC (Scan): BP_BoomBarrier_C replicated open/destroyed visual resync.
local function sync_boom_barrier(barrier, now)
  if not mod_cfg or not mod_cfg.PrecinctDoorFix.Enabled or not mod_cfg.PrecinctDoorFix.SupportBorderBarriers then
    return false
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed or not UEBridge.IsValidObject(barrier) then
    return false
  end
  local id = register_barrier(barrier)
  if not id then
    return false
  end
  local is_open, ok_o = UEBridge.SafeGetProperty(barrier, "bIsOpen")
  if not ok_o or type(is_open) ~= "boolean" then
    local b_open, ok_bo = UEBridge.SafeGetProperty(barrier, "bOpen")
    if ok_bo and type(b_open) == "boolean" then
      is_open = b_open
    else
      is_open = false
    end
  end
  local is_destroyed, ok_d = UEBridge.SafeGetProperty(barrier, "bIsBoomDestroyed")
  local local_destroyed, ok_ld = UEBridge.SafeGetProperty(barrier, "bLocalIsBoomDestroyed")

  local decision = PatrolRules.evaluate_border_barrier_sync(state, id, {
    is_open = is_open == true,
    is_boom_destroyed = (ok_d and type(is_destroyed) == "boolean") and is_destroyed or nil,
    local_is_boom_destroyed = (ok_ld and type(local_destroyed) == "boolean") and local_destroyed or nil,
  }, now, mod_cfg.PrecinctDoorFix)
  if not decision.should_sync then
    return false
  end

  local synced = false
  if decision.sync_destroy_state then
    synced = UEBridge.SafeInvoke(barrier, "SyncBoomVisualDestroyState") == true
  end
  if decision.sync_open_state then
    local ok_set = UEBridge.SafeInvoke(barrier, "SetOpen", true) == true
    synced = synced or ok_set
  end
  if synced then
    PatrolRules.mark_border_object_synced(state, id, now)
    ModLog.Info(string.format("PrecinctDoorFix resynced BP_BoomBarrier_C (%s, reason=%s).", tostring(id), tostring(decision.reason)))
  end
  return synced
end

local function on_door_entered_pre(self_ctx)
  if not mod_cfg or not mod_cfg.PrecinctDoorFix.Enabled then
    return
  end
  local door = self_ctx and self_ctx:get() or nil
  local id = register_door(door)
  if id then
    PatrolRules.mark_door_area_entered(state, id, UEBridge.now_sec())
  end
end

local function on_door_entered_post(self_ctx)
  if not mod_cfg or not mod_cfg.PrecinctDoorFix.Enabled or not mod_cfg.PrecinctDoorFix.AutoRecoverStuckDoor then
    return
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end
  local door = self_ctx and self_ctx:get() or nil
  local id = register_door(door)
  if not id then
    return
  end
  local ch = UEBridge.GetLocalPlayerCharacter()
  local player_pos = read_actor_pos(ch)
  if not player_pos then
    return
  end
  evaluate_and_recover_door(door, id, player_pos, UEBridge.now_sec(), false)
end

local function on_door_exited(self_ctx)
  local door = self_ctx and self_ctx:get() or nil
  if UEBridge.IsValidObject(door) then
    local id = UEBridge.GetFullNameSafe(door)
    PatrolRules.mark_door_area_exited(state, id)
  end
end

-- CELL-01: Prevent decorative ambient NPCs (vanilla DA_HoldingCellBalancing.NpcSpawnChance = 55%)
-- from blocking precinct holding cells by setting NpcSpawnChance = 0.0 and bStartsOutEmpty = true
-- BEFORE HoldingCellsComponent:HandleGameFlowStateChanged populates cells.
local function unlock_holding_cell_actor(cell, is_host)
  if not UEBridge.IsValidObject(cell) or not mod_cfg or not mod_cfg.PrecinctDoorFix.MakeAllHoldingCellsUsable then
    return false
  end
  local cell_id = UEBridge.GetFullNameSafe(cell)
  local ok_emp, is_empty = UEBridge.SafeInvoke(cell, "IsEmpty")
  local starts_empty = UEBridge.SafeGetProperty(cell, "bStartsOutEmpty")
  local dec = PatrolRules.evaluate_holding_cell_unlock(cell_state, cell_id, {
    is_host = is_host == true,
    is_empty = (ok_emp and type(is_empty) == "boolean") and is_empty or true,
    starts_out_empty = starts_empty == true,
    can_interact = starts_empty == true,
  }, mod_cfg.PrecinctDoorFix)
  if not dec.should_unlock then
    return false
  end
  local changed = false
  if UEBridge.SafeSetProperty(cell, "bStartsOutEmpty", true) then
    changed = true
  end
  local cell_bal = UEBridge.SafeGetProperty(cell, "HoldingCellBalancing")
  if UEBridge.IsValidObject(cell_bal) and not patched_cell_balancing[cell_bal] then
    local ch_val, ok_ch = UEBridge.SafeGetProperty(cell_bal, "NpcSpawnChance")
    if ok_ch and type(ch_val) == "number" and ch_val > 0.0 then
      if UEBridge.SafeSetProperty(cell_bal, "NpcSpawnChance", 0.0) then
        patched_cell_balancing[cell_bal] = true
        changed = true
      end
    else
      patched_cell_balancing[cell_bal] = true
    end
  end
  if changed then
    ModLog.Once("cell01_unlock:" .. tostring(cell_id), "INFO", string.format(
      "PrecinctDoorFix (CELL-01) configured holding cell %s to stay empty & usable (bStartsOutEmpty=true).",
      tostring(cell_id)
    ))
  end
  return changed
end

local function unlock_precinct_holding_cells(precinct)
  if not mod_cfg or not mod_cfg.PrecinctDoorFix.Enabled or not mod_cfg.PrecinctDoorFix.MakeAllHoldingCellsUsable then
    return
  end
  local is_host = UEBridge.CanRunModule("HostAuthoritative", mod_cfg) and UEBridge.HasServerAuthority()
  if not is_host then
    return
  end

  local bal = UEBridge.IsValidObject(precinct) and UEBridge.SafeGetProperty(precinct, "HoldingCellBalancing") or nil
  if not UEBridge.IsValidObject(bal) then
    bal = UEBridge.FindFirstCached("HoldingCellBalancing")
  end
  if UEBridge.IsValidObject(bal) and not patched_cell_balancing[bal] then
    local cur_chance, ok_ch = UEBridge.SafeGetProperty(bal, "NpcSpawnChance")
    if ok_ch and type(cur_chance) == "number" and cur_chance > 0.0 then
      if UEBridge.SafeSetProperty(bal, "NpcSpawnChance", 0.0) then
        patched_cell_balancing[bal] = true
        ModLog.Once("cell01_spawn_chance", "INFO", string.format(
          "PrecinctDoorFix (CELL-01) set DA_HoldingCellBalancing.NpcSpawnChance %.1f -> 0.0 so all cells stay usable.",
          cur_chance
        ))
      end
    else
      patched_cell_balancing[bal] = true
    end
  end

  if not UEBridge.IsValidObject(precinct) then
    return
  end
  local cells_comp = UEBridge.SafeGetProperty(precinct, "HoldingCellsComponent")
  if not UEBridge.IsValidObject(cells_comp) then
    return
  end
  local cells, ok_arr = UEBridge.SafeGetProperty(cells_comp, "HoldingCells")
  if not ok_arr or cells == nil then
    return
  end
  pcall(function()
    local n = (cells.GetArrayNum ~= nil) and cells:GetArrayNum() or #cells
    if type(n) == "number" then
      for i = 1, math.min(n, 32) do
        local cell = cells[i]
        if UEBridge.IsValidObject(cell) then
          unlock_holding_cell_actor(cell, true)
        end
      end
    end
  end)
end

local function on_precinct_streaming_started(self_ctx)
  local precinct = self_ctx and self_ctx:get() or nil
  if UEBridge.IsValidObject(precinct) then
    register_precinct(precinct)
    ModLog.Debug("PrecinctDoorFix observed interior streaming start on " .. UEBridge.GetFullNameSafe(precinct))
    if mod_cfg and mod_cfg.PrecinctDoorFix.MakeAllHoldingCellsUsable then
      UEBridge.SafeExecuteWithDelay(math.floor(1200), function()
        unlock_precinct_holding_cells(precinct)
      end)
    end
  end
end

local function run_watchdog_step()
  if not mod_cfg or not mod_cfg.PrecinctDoorFix.Enabled or not mod_cfg.PrecinctDoorFix.AutoRecoverStuckDoor then
    return
  end
  if tracked_count <= 0 then
    return
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end
  local ch = UEBridge.GetLocalPlayerCharacter()
  local player_pos = read_actor_pos(ch)
  if not player_pos then
    return
  end

  local now = UEBridge.now_sec()
  local host_allowed = UEBridge.CanRunModule("HostAuthoritative", mod_cfg) == true
  for id, ref in pairs(tracked_doors) do
    if not UEBridge.IsValidObject(ref.obj) then
      tracked_doors[id] = nil
      tracked_count = math.max(0, tracked_count - 1)
      PatrolRules.untrack_precinct_door(state, id)
    else
      evaluate_and_recover_door(ref.obj, id, player_pos, now, false, host_allowed)
    end
  end
end

function PrecinctDoorFix.trigger_manual_unstuck()
  if not mod_cfg or not mod_cfg.PrecinctDoorFix.Enabled then
    return
  end
  local allowed, role, deny_reason = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    ModLog.Once("mp04_denied:" .. tostring(deny_reason), "DEBUG", "PrecinctDoorFix manual unstuck skipped (" .. tostring(deny_reason) .. ", role=" .. role .. ").")
    return
  end

  local ch = UEBridge.GetLocalPlayerCharacter()
  local player_pos = read_actor_pos(ch)
  if not player_pos then
    ModLog.Info("PrecinctDoorFix manual unstuck skipped: local player position unavailable.")
    return
  end

  local now = UEBridge.now_sec()
  tracked_count = prune_map(tracked_doors, MAX_TRACKED_DOORS, function(rem_id)
    PatrolRules.untrack_precinct_door(state, rem_id)
  end)

  local best_id, best_door, best_dist = nil, nil, math.huge
  for id, ref in pairs(tracked_doors) do
    if UEBridge.IsValidObject(ref.obj) then
      local dpos = read_actor_pos(ref.obj)
      local dist = distance_3d(player_pos, dpos)
      if dist <= MANUAL_DOOR_MAX_DISTANCE_CM and dist < best_dist then
        best_id = id
        best_door = ref.obj
        best_dist = dist
      end
    end
  end

  if best_door then
    local ok, reason = evaluate_and_recover_door(best_door, best_id, player_pos, now, true)
    if not ok then
      ModLog.Info(string.format("PrecinctDoorFix manual unstuck refused/skipped (reason=%s, dist=%.0fcm).", tostring(reason), best_dist))
    end
    return
  end

  -- Fallback: check nearby DLC Scan Inspection Booth doors when SupportBorderDoors is enabled.
  if mod_cfg.PrecinctDoorFix.SupportBorderDoors then
    tracked_booth_count = prune_map(tracked_booths, MAX_TRACKED_BORDER_OBJECTS)
    local best_booth, best_bdist = nil, math.huge
    for _, ref in pairs(tracked_booths) do
      if UEBridge.IsValidObject(ref.obj) then
        local bpos = read_actor_pos(ref.obj)
        local dist = distance_3d(player_pos, bpos)
        if dist <= MANUAL_DOOR_MAX_DISTANCE_CM and dist < best_bdist then
          best_booth = ref.obj
          best_bdist = dist
        end
      end
    end
    if best_booth and sync_inspection_booth(best_booth, now) then
      return
    end
  end

  ModLog.Info("PrecinctDoorFix manual unstuck skipped: no precinct or border door within 500 cm.")
end

function PrecinctDoorFix.init(cfg)
  mod_cfg = cfg
  state = PatrolRules.create_precinct_door_state()
  cell_state = PatrolRules.create_holding_cell_state()
  patched_cell_balancing = setmetatable({}, { __mode = "k" })
  tracked_doors = {}
  tracked_count = 0
  tracked_precincts = {}
  tracked_precinct_count = 0
  tracked_booths = {}
  tracked_booth_count = 0
  tracked_barriers = {}
  tracked_barrier_count = 0

  local sec = cfg.PrecinctDoorFix
  if not sec.Enabled then
    ModLog.Debug("PrecinctDoorFix disabled in config.ini.")
    return
  end

  UEBridge.SafeNotifyOnNewObject(DOOR_CLASS_PATH, register_door)
  UEBridge.SafeNotifyOnNewObject(PRECINCT_CLASS_PATH, register_precinct)

  UEBridge.SafeRegisterHook("MP04.DoorEnter", DOOR_ENTER_HOOKS, on_door_entered_pre, on_door_entered_post)
  UEBridge.SafeRegisterHook("MP04.DoorExit", DOOR_EXIT_HOOKS, on_door_exited)
  UEBridge.SafeRegisterHook("MP04.DoorEndPlay", DOOR_ENDPLAY_HOOKS, function(self_ctx)
    unregister_door(self_ctx and self_ctx:get() or nil)
  end)
  UEBridge.SafeRegisterHook("MP04.PrecinctMulticastStream", PRECINCT_MULTICAST_STREAM_HOOKS, on_precinct_streaming_started)
  UEBridge.SafeRegisterHook("MP04.PrecinctBPStream", PRECINCT_BP_STREAM_HOOKS, on_precinct_streaming_started)

  if sec.MakeAllHoldingCellsUsable then
    -- Pre-hook BEFORE HoldingCellsComponent populates ambient prisoners on game-flow change.
    UEBridge.SafeRegisterHook("CELL01.HoldingCellsFlowPre", HOLDING_CELL_FLOW_HOOKS, function(self_ctx)
      local comp = self_ctx and self_ctx:get() or nil
      local precinct = nil
      if UEBridge.IsValidObject(comp) then
        local ok_o, own = UEBridge.SafeInvoke(comp, "GetOwner")
        if ok_o and UEBridge.IsValidObject(own) then
          precinct = own
        end
      end
      unlock_precinct_holding_cells(precinct)
    end)
    UEBridge.SafeRegisterHook("CELL01.ShiftReset", HOLDING_CELL_SHIFT_RESET_HOOKS, nil, function()
      cell_state = PatrolRules.create_holding_cell_state()
      UEBridge.SafeExecuteWithDelay(math.floor(2000), function()
        for _, ref in pairs(tracked_precincts) do
          if UEBridge.IsValidObject(ref.obj) then
            unlock_precinct_holding_cells(ref.obj)
          end
        end
      end)
    end)
    UEBridge.SafeRegisterHook("CELL01.CanInteractHoldingCell", HOLDING_CELL_CAN_INTERACT_HOOKS, function(self_ctx, target_param)
      local is_host = UEBridge.CanRunModule("HostAuthoritative", mod_cfg) and UEBridge.HasServerAuthority()
      if not is_host then
        return
      end
      local cell = nil
      if target_param ~= nil then
        local ok_t, t = pcall(function()
          return target_param:get()
        end)
        if ok_t and UEBridge.IsValidObject(t) then
          cell = t
        end
      end
      if UEBridge.IsValidObject(cell) then
        unlock_holding_cell_actor(cell, true)
      else
        for _, ref in pairs(tracked_precincts) do
          if UEBridge.IsValidObject(ref.obj) then
            unlock_precinct_holding_cells(ref.obj)
          end
        end
      end
    end)
    UEBridge.SafeRegisterHook("CELL01.PlaceNpcInCell", HOLDING_CELL_ACTIVATE_HOOKS, function(self_ctx)
      local ab = self_ctx and self_ctx:get() or nil
      if not UEBridge.IsValidObject(ab) then
        return
      end
      local cell = UEBridge.SafeGetProperty(ab, "InteractionTargetEntity")
      if not UEBridge.IsValidObject(cell) then
        local ok_p, pref = UEBridge.SafeInvoke(ab, "GetPreferredInteractableActor")
        if ok_p and UEBridge.IsValidObject(pref) then
          cell = pref
        end
      end
      if UEBridge.IsValidObject(cell) then
        PatrolRules.mark_cell_player_occupied(cell_state, UEBridge.GetFullNameSafe(cell), UEBridge.now_sec())
      end
    end)
  end

  if sec.SupportBorderDoors then
    UEBridge.SafeNotifyOnNewObject(INSPECTION_BOOTH_CLASS_PATH, register_booth)
    UEBridge.SafeRegisterHook("MP04.BorderBoothRep", BOOTH_REP_DOOR_HOOKS, nil, function(self_ctx)
      local booth = self_ctx and self_ctx:get() or nil
      if UEBridge.IsValidObject(booth) then
        UEBridge.SafeExecuteWithDelay(math.floor(100), function()
          sync_inspection_booth(booth, UEBridge.now_sec())
        end)
      end
    end)
  end

  if sec.SupportBorderBarriers then
    UEBridge.SafeNotifyOnNewObject(BOOM_BARRIER_CLASS_PATH, register_barrier)
    UEBridge.SafeRegisterHook("MP04.BorderBarrierOpen", BARRIER_REP_OPEN_HOOKS, nil, function(self_ctx)
      local barrier = self_ctx and self_ctx:get() or nil
      if UEBridge.IsValidObject(barrier) then
        UEBridge.SafeExecuteWithDelay(math.floor(100), function()
          sync_boom_barrier(barrier, UEBridge.now_sec())
        end)
      end
    end)
    UEBridge.SafeRegisterHook("MP04.BorderBarrierDestroyed", BARRIER_REP_DESTROYED_HOOKS, nil, function(self_ctx)
      local barrier = self_ctx and self_ctx:get() or nil
      if UEBridge.IsValidObject(barrier) then
        UEBridge.SafeExecuteWithDelay(math.floor(100), function()
          sync_boom_barrier(barrier, UEBridge.now_sec())
        end)
      end
    end)
  end

  UEBridge.RegisterNativeUnstuckHandler("PrecinctDoorFix.Unstuck", PrecinctDoorFix.trigger_manual_unstuck)

  local interval_ms = math.max(1000, math.floor(2000))
  UEBridge.StartLoop("PrecinctDoorFix.Watchdog", interval_ms, run_watchdog_step)
end

return PrecinctDoorFix
