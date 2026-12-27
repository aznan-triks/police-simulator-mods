-- Pure Lua domain logic for PatrolFixAndQoL.
-- Layer: src/Logic/ (zero engine or loader dependencies; deterministic and unit-testable).

local PatrolRules = {}

-- Exact 5 compartments verified in GA_SearchNpv_Base.uasset (EVehicleDoor / NPV.DoorInteraction.*).
PatrolRules.VEHICLE_SLOTS = {
  "FrontLeft",
  "FrontRight",
  "BackLeft",
  "BackRight",
  "Trunk",
}

-- Verified EAbilityJustification enum layout from Boston-Win64-Shipping.exe:
-- 0=None, 1=Justified, 2=Unjustified, 3=JustifiedEvidence, 4=JustifiedEvidenceSeverity,
-- 5=UnjustifiedEvidence, 6=UnjustifiedEvidenceSeverity, 7=JustifiedDuplicate,
-- 8=UnjustifiedWrongReason, 9=PreviouslyJustified.
local JUSTIFIED_ENUM_NUMBERS = {
  [1] = true,
  [3] = true,
  [4] = true,
  [7] = true,
  [9] = true,
}

function PatrolRules.is_ability_justification_valid(val)
  if type(val) == "boolean" then
    return val
  end
  if type(val) == "number" then
    return JUSTIFIED_ENUM_NUMBERS[math.floor(val)] == true
  end
  if type(val) == "string" then
    local lower = string.lower(val)
    if lower == "" or lower == "none" or lower:find("unjustified", 1, true) ~= nil then
      return false
    end
    return lower:find("justified", 1, true) ~= nil
  end
  return false
end

local function is_finite_number(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function is_valid_pos(pos)
  return type(pos) == "table"
    and is_finite_number(pos.x)
    and is_finite_number(pos.y)
    and is_finite_number(pos.z)
end

local function distance_xy(a, b)
  local dx = a.x - b.x
  local dy = a.y - b.y
  return math.sqrt(dx * dx + dy * dy)
end

local function purge_timestamp_map(tbl, now_sec, ttl_sec)
  if type(tbl) ~= "table" or not is_finite_number(now_sec) then
    return
  end
  local ttl = is_finite_number(ttl_sec) and ttl_sec or 120.0
  for k, v in pairs(tbl) do
    local ts = (type(v) == "table") and v.at or v
    if not is_finite_number(ts) or (now_sec - ts) > ttl then
      tbl[k] = nil
    end
  end
end

-- ============================================================================
-- 1. INP-01: On-Foot Input Fix (GA_GreetNpc lock watchdog & recovery)
-- ============================================================================

function PatrolRules.create_input_fix_state()
  return {
    greet_active = false,
    greet_started_at = nil,
    last_greet_event_at = -1e9,
    last_recovery_at = -1e9,
    recovery_count = 0,
  }
end

function PatrolRules.on_greet_started(state, now_sec)
  state.greet_active = true
  state.greet_started_at = now_sec
  if is_finite_number(now_sec) then
    state.last_greet_event_at = now_sec
  end
end

function PatrolRules.on_greet_ended(state, now_sec)
  state.greet_active = false
  state.greet_started_at = nil
  if is_finite_number(now_sec) then
    state.last_greet_event_at = now_sec
  end
end

function PatrolRules.evaluate_greet_lock(state, ctx, now_sec, cfg)
  if not cfg or not cfg.Enabled then
    return { should_recover = false, reason = "disabled" }
  end
  local cooldown = cfg.RecoveryCooldownSec or 0
  if (now_sec - (state.last_recovery_at or -1e9)) < cooldown then
    return { should_recover = false, reason = "cooldown" }
  end

  if ctx and ctx.manual_trigger then
    return {
      should_recover = true,
      reason = "manual_hotkey",
      cancel_greet = true,
      restore_input_mode = cfg.RestoreGameOnlyInputMode == true,
    }
  end

  if ctx and ctx.tool_switched and state.greet_active and cfg.AutoRecoverOnToolSwitch then
    return {
      should_recover = true,
      reason = "greet_interrupted_by_tool_switch",
      cancel_greet = true,
      restore_input_mode = cfg.RestoreGameOnlyInputMode == true,
    }
  end

  if state.greet_active and cfg.AutoRecoverOnTimeout and is_finite_number(state.greet_started_at) then
    local elapsed = now_sec - state.greet_started_at
    if elapsed >= (cfg.GreetLockTimeoutSec or 3.5) then
      return {
        should_recover = true,
        reason = "greet_timeout_exceeded",
        elapsed_sec = elapsed,
        cancel_greet = true,
        restore_input_mode = cfg.RestoreGameOnlyInputMode == true,
      }
    end
  end

  -- Fail-closed & greet-scoped orphan cursor recovery.
  local greet_window = cfg.OrphanCursorGreetWindowSec or 10.0
  local recent_greet = state.greet_active
    or (is_finite_number(state.last_greet_event_at) and (now_sec - state.last_greet_event_at) <= greet_window)
  if ctx
    and cfg.AutoRecoverOrphanCursor == true
    and cfg.RestoreGameOnlyInputMode == true
    and ctx.on_foot == true
    and ctx.cursor_stuck_visible == true
    and ctx.any_menu_open == false
    and recent_greet
  then
    return {
      should_recover = true,
      reason = "orphan_cursor_on_foot",
      cancel_greet = state.greet_active,
      restore_input_mode = true,
    }
  end

  return { should_recover = false, reason = "healthy" }
end

function PatrolRules.mark_input_recovered(state, now_sec)
  state.greet_active = false
  state.greet_started_at = nil
  state.last_recovery_at = now_sec
  state.recovery_count = (state.recovery_count or 0) + 1
end

-- ============================================================================
-- 2. QOL-01: One-Click Full Vehicle Search (5-compartment planner)
-- ============================================================================

function PatrolRules.plan_vehicle_search(slot_states, triggered_slot, ctx, cfg)
  if not cfg or not cfg.Enabled then
    return { slots = {}, mode = "none", reason = "disabled" }
  end

  local is_truck = ctx and ctx.is_truck == true
  if is_truck and not cfg.IncludeTrucks then
    return { slots = {}, mode = "none", reason = "trucks_disabled" }
  end

  -- Fail-closed host authority check (matches BackupUnstuck / ConductPointsGuard).
  local is_host = (ctx ~= nil) and (ctx.is_host == true)
  if not is_host and not cfg.AllowGuestRequest then
    return { slots = {}, mode = "none", reason = "guest_not_authorized" }
  end

  local is_justified = (ctx ~= nil) and (ctx.is_justified == true)
  if cfg.RequireJustifiedSearch and not is_justified then
    return { slots = {}, mode = "none", reason = "unjustified_search" }
  end

  local searched_map = {}
  if type(slot_states) == "table" then
    for k, v in pairs(slot_states) do
      if type(v) == "table" then
        if v.name then
          searched_map[v.name] = v.searched == true
        end
      else
        searched_map[k] = v == true
      end
    end
  end

  local max_slots = math.floor(cfg.MaxSlotsPerSearch or 5)
  local mode = (cfg.Mode == "instant") and "instant" or "sequential"
  local step_delay_ms = (mode == "instant") and 0 or math.floor(cfg.SequentialDelayMs or 350)

  local plan = {}
  local scheduled_index = 0
  for _, slot_name in ipairs(PatrolRules.VEHICLE_SLOTS) do
    if #plan >= max_slots then
      break
    end
    local allow_slot = true
    if slot_name == "Trunk" and not cfg.IncludeTrunk then
      allow_slot = false
    end
    if allow_slot and slot_name == triggered_slot then
      allow_slot = false
    end
    if allow_slot and searched_map[slot_name] == true then
      allow_slot = false
    end
    if allow_slot then
      scheduled_index = scheduled_index + 1
      plan[#plan + 1] = {
        slot = slot_name,
        delay_ms = (mode == "instant") and 0 or math.floor(scheduled_index * step_delay_ms),
      }
    end
  end

  if #plan == 0 then
    return { slots = {}, mode = mode, reason = "all_slots_already_searched" }
  end

  return {
    slots = plan,
    mode = mode,
    reason = "planned",
  }
end

-- ============================================================================
-- 3. SHF-01: Shift Resume Fix (stale ReturnToPrecinct / Debrief detection)
-- ============================================================================

function PatrolRules.evaluate_resumed_shift(ctx, cfg)
  if not cfg or not cfg.Enabled then
    return { action = "none", reason = "disabled" }
  end
  if not ctx then
    return { action = "none", reason = "missing_context" }
  end
  if ctx.is_host ~= true then
    return { action = "none", reason = "guest_not_authorized" }
  end
  if not ctx.was_active_shift_resumed then
    return { action = "none", reason = "fresh_shift" }
  end

  local elapsed = ctx.elapsed_since_load_sec or 0
  local window = cfg.ResumeDetectionWindowSec or 15.0
  local state_name = tostring(ctx.flow_state or "")
  local is_end_state = (state_name == "ReturnToPrecinct" or state_name == "ReturnToPrecinctState"
    or state_name == "Debrief" or state_name == "DebriefState")

  if is_end_state and elapsed <= window then
    local action = (cfg.ActionMode == "suppress_only") and "suppress_reminder" or "transition_to_shift_selection"
    return {
      action = action,
      suppress_reminder = cfg.SuppressStaleShiftOverReminder == true,
      reason = "stale_resumed_end_state",
    }
  end

  if ctx.is_overtime_reminder and cfg.SuppressStaleShiftOverReminder and elapsed <= window then
    return {
      action = "suppress_reminder",
      suppress_reminder = true,
      reason = "stale_overtime_reminder_after_resume",
    }
  end

  return { action = "none", reason = "normal_resumed_shift" }
end

-- ============================================================================
-- 4. SHF-02 + QOL-03: Shift End Fix & Clean Manual End-Shift
-- ============================================================================

function PatrolRules.create_shift_end_state()
  return {
    last_force_end_at = -1e9,
    terminal_tag_cleared_count = 0,
  }
end

function PatrolRules.evaluate_shift_end_request(state, ctx, now_sec, cfg)
  if not cfg or not cfg.Enabled then
    return { allowed = false, action = "none", reason = "disabled" }
  end
  if not ctx then
    return { allowed = false, action = "none", reason = "missing_context" }
  end

  local clear_tag = (ctx.has_stuck_terminal_tag == true) and (cfg.AutoClearStuckTerminalTag == true)

  if ctx.trigger == "stuck_terminal_interaction" then
    if clear_tag then
      return {
        allowed = true,
        action = "clear_stuck_terminal_tag",
        clear_terminal_tag = true,
        reason = "orphan_terminal_tag",
      }
    end
    return { allowed = false, action = "none", reason = "auto_clear_disabled" }
  end

  -- Manual Force End Shift request
  local cooldown = cfg.ForceEndCooldownSec or 5.0
  if (now_sec - (state.last_force_end_at or -1e9)) < cooldown then
    return { allowed = false, action = "none", reason = "cooldown" }
  end

  if ctx.is_host ~= true then
    return {
      allowed = clear_tag,
      action = clear_tag and "clear_stuck_terminal_tag" or "none",
      clear_terminal_tag = clear_tag,
      reason = "guest_cannot_force_host_shift_end",
    }
  end

  local is_career = ctx.is_open_patrol == false
  local timer_expired = ctx.shift_timer_expired == true or ctx.in_return_to_precinct == true
  if is_career and not timer_expired and not cfg.AllowEarlyEndInCareer then
    return {
      allowed = false,
      action = "none",
      clear_terminal_tag = clear_tag,
      reason = "career_early_end_disabled",
    }
  end

  return {
    allowed = true,
    action = "request_clean_shift_end",
    clear_terminal_tag = clear_tag,
    reason = timer_expired and "shift_ready_to_end" or "early_end_allowed",
  }
end

function PatrolRules.mark_shift_end_requested(state, now_sec)
  state.last_force_end_at = now_sec
end

-- ============================================================================
-- 5. AI-01: Patrol Zone Grace & Buffer Extension
-- ============================================================================

function PatrolRules.create_patrol_zone_state()
  return {
    grace_active = false,
    grace_started_at = nil,
    grace_reason = nil,
  }
end

function PatrolRules.effective_buffer_radius_cm(base_cm, extra_meters)
  local base = is_finite_number(base_cm) and base_cm or 0
  local extra = is_finite_number(extra_meters) and extra_meters or 0
  return base + (extra * 100.0)
end

function PatrolRules.compute_jurisdiction_radii(base_city_m, base_highway_m, cfg)
  if not cfg or cfg.Enabled ~= true or cfg.ExtendServerJurisdictionBuffer ~= true then
    return { should_patch = false, city_m = base_city_m, highway_m = base_highway_m, reason = "disabled" }
  end
  local extra = is_finite_number(cfg.ExtraBufferRadiusMeters) and math.max(0.0, cfg.ExtraBufferRadiusMeters) or 0.0
  if extra <= 0.0 then
    return { should_patch = false, city_m = base_city_m, highway_m = base_highway_m, reason = "zero_extra_radius" }
  end
  local city = is_finite_number(base_city_m) and (base_city_m + extra) or nil
  local highway = is_finite_number(base_highway_m) and (base_highway_m + extra) or nil
  return {
    should_patch = (city ~= nil or highway ~= nil),
    city_m = city,
    highway_m = highway,
    extra_m = extra,
    reason = "jurisdiction_buffer_extended",
  }
end

function PatrolRules.compute_pullover_lookahead(current_spots, cfg)
  if not cfg or cfg.Enabled ~= true or cfg.KeepTrafficStopsInPatrolZone ~= true then
    return { should_clamp = false, target_spots = current_spots, reason = "disabled" }
  end
  if not is_finite_number(current_spots) then
    return { should_clamp = false, target_spots = current_spots, reason = "invalid_value" }
  end
  local floored = math.floor(current_spots)
  if floored > 1 then
    return {
      should_clamp = true,
      target_spots = 1,
      reason = "clamp_pullover_lookahead_in_zone",
    }
  end
  return { should_clamp = false, target_spots = floored, reason = "already_tight" }
end

function PatrolRules.evaluate_buffer_grace(state, ctx, now_sec, cfg)
  if not cfg or not cfg.Enabled then
    state.grace_active = false
    return { suppress_warning = false, grace_remaining_sec = 0, reason = "disabled" }
  end
  if not ctx or not ctx.is_leaving_area then
    state.grace_active = false
    state.grace_started_at = nil
    state.grace_reason = nil
    return { suppress_warning = false, grace_remaining_sec = 0, reason = "inside_assigned_area" }
  end

  local eligible_reason = nil
  if ctx.has_active_pursuit and cfg.GraceDuringPursuit then
    eligible_reason = "active_pursuit"
  elseif ctx.has_active_encounter and cfg.GraceDuringActiveEncounter then
    eligible_reason = "active_encounter"
  end

  if not eligible_reason then
    state.grace_active = false
    state.grace_started_at = nil
    state.grace_reason = nil
    return { suppress_warning = false, grace_remaining_sec = 0, reason = "no_active_pursuit_or_encounter" }
  end

  if not state.grace_active or not is_finite_number(state.grace_started_at) then
    state.grace_active = true
    state.grace_started_at = now_sec
    state.grace_reason = eligible_reason
  end

  local duration = cfg.PursuitGraceDurationSec or 45.0
  local elapsed = now_sec - state.grace_started_at
  local remaining = duration - elapsed
  if remaining > 0 then
    return {
      suppress_warning = cfg.SuppressOutOfZoneWarningDuringGrace == true,
      grace_remaining_sec = remaining,
      reason = eligible_reason,
    }
  end

  state.grace_active = false
  return {
    suppress_warning = false,
    grace_remaining_sec = 0,
    reason = "grace_expired",
  }
end

-- ============================================================================
-- 6. QOL-05 + PHY-01/PHY-02: Safe Position History & Fall-Through-Map Unstuck
-- ============================================================================

function PatrolRules.create_unstuck_state()
  return {
    history = {},
    last_sample_at = -1e9,
    last_teleport_at = -1e9,
    teleport_count = 0,
  }
end

function PatrolRules.record_safe_position(state, pos, ctx, now_sec, cfg)
  if not cfg or not cfg.Enabled then
    return false, "disabled"
  end
  if not is_valid_pos(pos) then
    return false, "invalid_position"
  end
  if ctx and ctx.is_grounded == false then
    return false, "not_grounded"
  end
  if pos.z < (cfg.FallThresholdZ or -500.0) then
    return false, "below_fall_threshold"
  end

  local interval = cfg.SampleIntervalSec or 2.0
  if (now_sec - (state.last_sample_at or -1e9)) < interval then
    return false, "sample_interval"
  end

  local history = state.history
  local min_dist = cfg.MinRecordDistanceCm or 150.0
  if #history > 0 then
    local last_pos = history[#history]
    if distance_xy(last_pos, pos) < min_dist and math.abs(last_pos.z - pos.z) < min_dist then
      return false, "too_close_to_last"
    end
  end

  history[#history + 1] = { x = pos.x, y = pos.y, z = pos.z, recorded_at = now_sec }
  local max_keep = math.max(1, math.floor(cfg.MaxHistoryPositions or 10))
  while #history > max_keep do
    table.remove(history, 1)
  end

  state.last_sample_at = now_sec
  return true, "recorded"
end

function PatrolRules.evaluate_fall_guard(state, current_pos, now_sec, cfg)
  if not cfg or not cfg.Enabled or not cfg.AutoFallGuard then
    return { should_teleport = false, reason = "disabled" }
  end
  if not is_valid_pos(current_pos) then
    return { should_teleport = false, reason = "invalid_position" }
  end
  if current_pos.z >= (cfg.FallThresholdZ or -500.0) then
    return { should_teleport = false, reason = "safe_altitude" }
  end

  local cooldown = cfg.TeleportCooldownSec or 3.0
  if (now_sec - (state.last_teleport_at or -1e9)) < cooldown then
    return { should_teleport = false, reason = "cooldown" }
  end

  if #state.history == 0 then
    return { should_teleport = false, reason = "no_safe_history" }
  end

  local anchor = state.history[#state.history]
  local lift = cfg.SafeLiftOffsetZ or 120.0
  return {
    should_teleport = true,
    reason = "fall_below_threshold",
    target = { x = anchor.x, y = anchor.y, z = anchor.z + lift },
  }
end

function PatrolRules.plan_manual_unstuck(state, now_sec, cfg)
  if not cfg or not cfg.Enabled then
    return { should_teleport = false, reason = "disabled" }
  end
  local cooldown = cfg.TeleportCooldownSec or 3.0
  if (now_sec - (state.last_teleport_at or -1e9)) < cooldown then
    return { should_teleport = false, reason = "cooldown" }
  end
  if #state.history == 0 then
    return { should_teleport = false, reason = "no_safe_history" }
  end

  local anchor = state.history[#state.history]
  local lift = cfg.SafeLiftOffsetZ or 120.0
  return {
    should_teleport = true,
    reason = "manual_unstuck",
    target = { x = anchor.x, y = anchor.y, z = anchor.z + lift },
  }
end

function PatrolRules.mark_teleported(state, now_sec)
  state.last_teleport_at = now_sec
  state.teleport_count = (state.teleport_count or 0) + 1
end

-- ============================================================================
-- 7. AI-02 / ACC-01 / QOL-02: Backup Service Vehicle Unstuck (HostAuthoritative)
-- ============================================================================

function PatrolRules.create_backup_unstuck_state()
  return {
    vehicles = {},
    last_manual_at = -1e9,
    action_count = 0,
  }
end

function PatrolRules.is_service_vehicle_kind_enabled(kind, cfg)
  if not cfg or not cfg.Enabled then
    return false
  end
  if kind == "TowTruck" then
    return cfg.IncludeTowTruck == true
  elseif kind == "ArrestTransport" then
    return cfg.IncludeArrestTransport == true
  elseif kind == "Ambulance" then
    return cfg.IncludeAmbulance == true
  end
  return false
end

function PatrolRules.track_service_vehicle(state, vehicle_id, kind, pos, now_sec)
  if not vehicle_id or not kind then
    return nil
  end
  local entry = state.vehicles[vehicle_id]
  if not entry then
    entry = {
      id = vehicle_id,
      kind = kind,
      last_pos = is_valid_pos(pos) and { x = pos.x, y = pos.y, z = pos.z } or nil,
      last_moved_at = now_sec,
      last_action_at = -1e9,
      stall_attempts = 0,
    }
    state.vehicles[vehicle_id] = entry
  else
    entry.kind = kind
    if is_valid_pos(pos) and not entry.last_pos then
      entry.last_pos = { x = pos.x, y = pos.y, z = pos.z }
      entry.last_moved_at = now_sec
    end
  end
  return entry
end

function PatrolRules.untrack_service_vehicle(state, vehicle_id)
  if vehicle_id then
    state.vehicles[vehicle_id] = nil
  end
end

function PatrolRules.evaluate_stalled_service_vehicle(state, vehicle_id, current_pos, ctx, now_sec, cfg)
  if not cfg or not cfg.Enabled or not cfg.AutoUnstuckStalledService then
    return { should_act = false, action = "none", reason = "disabled" }
  end
  if not ctx or ctx.is_host ~= true then
    return { should_act = false, action = "none", reason = "guest_not_authorized" }
  end
  local entry = state.vehicles[vehicle_id]
  if not entry then
    return { should_act = false, action = "none", reason = "untracked" }
  end
  if not PatrolRules.is_service_vehicle_kind_enabled(entry.kind, cfg) then
    return { should_act = false, action = "none", reason = "kind_disabled" }
  end
  if not is_valid_pos(current_pos) then
    return { should_act = false, action = "none", reason = "invalid_position" }
  end

  -- Active-intervention safeguard: never auto-nudge/reset a service unit actively towing or at an active scene.
  if ctx.has_towed_vehicle == true or ctx.in_active_intervention == true then
    return { should_act = false, action = "none", reason = "active_intervention" }
  end
  local safe_radius = is_finite_number(cfg.ActiveSceneSafeRadiusCm) and cfg.ActiveSceneSafeRadiusCm or 2500.0
  if safe_radius > 0 and is_valid_pos(ctx.player_pos) then
    if distance_xy(current_pos, ctx.player_pos) <= safe_radius then
      return { should_act = false, action = "none", reason = "near_active_scene" }
    end
  end

  local min_move = cfg.StallMinMoveCm or 120.0
  if not entry.last_pos or distance_xy(entry.last_pos, current_pos) >= min_move then
    entry.last_pos = { x = current_pos.x, y = current_pos.y, z = current_pos.z }
    entry.last_moved_at = now_sec
    entry.stall_attempts = 0
    return { should_act = false, action = "none", reason = "moving" }
  end

  local stalled_for = now_sec - (entry.last_moved_at or now_sec)
  local timeout = cfg.StallTimeoutSec or 45.0
  if stalled_for < timeout then
    return { should_act = false, action = "none", reason = "within_timeout", stalled_sec = stalled_for }
  end

  -- Separate last_action_at vs last_moved_at so ManualCooldownSec governs retries cleanly.
  local cooldown = cfg.ManualCooldownSec or 4.0
  if (now_sec - (entry.last_action_at or -1e9)) < cooldown then
    return { should_act = false, action = "none", reason = "cooldown" }
  end

  local mode = cfg.ActionMode or "nudge_or_reset"
  local action = "nudge"
  if mode == "reset_only" then
    action = "reset_vehicle"
  elseif mode == "despawn_fallback" and entry.stall_attempts >= 1 then
    action = "force_resolve"
  elseif entry.stall_attempts >= 1 then
    action = "reset_vehicle"
  end

  return {
    should_act = true,
    action = action,
    kind = entry.kind,
    stalled_sec = stalled_for,
    reason = "service_vehicle_stalled",
  }
end

-- Selects ONLY the single nearest stalled (or nearest tracked) service vehicle within ManualMaxDistanceCm.
function PatrolRules.plan_manual_backup_unstuck(state, ctx, now_sec, cfg)
  if not cfg or not cfg.Enabled then
    return { should_act = false, action = "none", reason = "disabled" }
  end
  if not ctx or ctx.is_host ~= true then
    return { should_act = false, action = "none", reason = "guest_not_authorized" }
  end
  local cooldown = cfg.ManualCooldownSec or 4.0
  if (now_sec - (state.last_manual_at or -1e9)) < cooldown then
    return { should_act = false, action = "none", reason = "cooldown" }
  end

  local max_dist = is_finite_number(cfg.ManualMaxDistanceCm) and cfg.ManualMaxDistanceCm or 15000.0
  local stall_timeout = cfg.StallTimeoutSec or 45.0
  local player_pos = ctx.player_pos
  local best_stalled_id, best_stalled_dist = nil, math.huge
  local best_any_id, best_any_dist = nil, math.huge
  local eligible_count = 0

  for id, entry in pairs(state.vehicles) do
    if PatrolRules.is_service_vehicle_kind_enabled(entry.kind, cfg) then
      local vpos = (ctx.positions and ctx.positions[id]) or entry.last_pos
      local dist = 0.0
      local in_range = true
      if is_valid_pos(player_pos) then
        if is_valid_pos(vpos) then
          dist = distance_xy(player_pos, vpos)
          in_range = (dist <= max_dist)
        else
          in_range = false
        end
      end
      if in_range then
        eligible_count = eligible_count + 1
        local stalled_for = now_sec - (entry.last_moved_at or now_sec)
        if stalled_for >= stall_timeout and dist < best_stalled_dist then
          best_stalled_id = id
          best_stalled_dist = dist
        end
        if dist < best_any_dist then
          best_any_id = id
          best_any_dist = dist
        end
      end
    end
  end

  local target_id = best_stalled_id or best_any_id
  if not target_id then
    return { should_act = false, action = "none", reason = "no_nearby_service_vehicles" }
  end

  local mode = cfg.ActionMode or "nudge_or_reset"
  local action = (mode == "despawn_fallback") and "force_resolve" or "reset_vehicle"
  return {
    should_act = true,
    action = action,
    target_id = target_id,
    target_distance_cm = best_stalled_id and best_stalled_dist or best_any_dist,
    tracked_count = eligible_count,
    reason = best_stalled_id and "manual_nearest_stalled_backup" or "manual_nearest_backup",
  }
end

function PatrolRules.mark_backup_action(state, vehicle_id, now_sec, is_manual)
  if vehicle_id and state.vehicles[vehicle_id] then
    local entry = state.vehicles[vehicle_id]
    entry.last_action_at = now_sec
    entry.stall_attempts = (entry.stall_attempts or 0) + 1
  end
  if is_manual then
    state.last_manual_at = now_sec
  end
  state.action_count = (state.action_count or 0) + 1
end

-- ============================================================================
-- 8. ARR-01 / ARR-03 / ARR-04 / CP-01..06: Conduct Points False-Positive Guard (HostAuthoritative)
-- ============================================================================

local POST_RELEASE_SPATIAL_RADIUS_CM = 1500.0

function PatrolRules.create_cp_guard_state()
  return {
    frisked_weapon_npcs = {},
    frisked_drug_npcs = {},
    self_defense_vehicles = {},
    self_defense_npc_to_vehicle = {},
    released_npcs = {},
    recent_releases = {},
    aim_target_history = {},
    protected_count = 0,
  }
end

function PatrolRules.purge_cp_guard_state(state, now_sec, cfg)
  if not state or not is_finite_number(now_sec) then
    return
  end
  purge_timestamp_map(state.frisked_weapon_npcs, now_sec, 120.0)
  purge_timestamp_map(state.frisked_drug_npcs, now_sec, 120.0)
  purge_timestamp_map(state.self_defense_vehicles, now_sec, 180.0)
  purge_timestamp_map(state.self_defense_npc_to_vehicle, now_sec, 180.0)
  local rel_ttl = math.max((cfg and cfg.PostReleaseTowGraceSec) or 20.0, 60.0)
  purge_timestamp_map(state.released_npcs, now_sec, rel_ttl)
  if type(state.recent_releases) == "table" then
    local kept = {}
    for _, rel in ipairs(state.recent_releases) do
      if is_finite_number(rel.at) and (now_sec - rel.at) <= rel_ttl then
        kept[#kept + 1] = rel
      end
    end
    state.recent_releases = kept
  end
end

function PatrolRules.record_frisk_illegal_weapon(state, npc_id, now_sec)
  purge_timestamp_map(state.frisked_weapon_npcs, now_sec, 120.0)
  if npc_id then
    state.frisked_weapon_npcs[npc_id] = now_sec
  end
end

function PatrolRules.record_frisk_illegal_drugs(state, npc_id, now_sec)
  state.frisked_drug_npcs = state.frisked_drug_npcs or {}
  purge_timestamp_map(state.frisked_drug_npcs, now_sec, 120.0)
  if npc_id then
    state.frisked_drug_npcs[npc_id] = now_sec
  end
end

function PatrolRules.record_self_defense_driver_vehicle(state, npc_id, vehicle_id, now_sec)
  state.self_defense_vehicles = state.self_defense_vehicles or {}
  state.self_defense_npc_to_vehicle = state.self_defense_npc_to_vehicle or {}
  purge_timestamp_map(state.self_defense_vehicles, now_sec, 180.0)
  purge_timestamp_map(state.self_defense_npc_to_vehicle, now_sec, 180.0)
  if vehicle_id then
    state.self_defense_vehicles[vehicle_id] = { npc_id = npc_id, at = now_sec }
  end
  if npc_id and vehicle_id then
    state.self_defense_npc_to_vehicle[npc_id] = { vehicle_id = vehicle_id, at = now_sec }
  end
end

function PatrolRules.record_npc_release(state, entity_id, now_sec, pos, vehicle_id)
  purge_timestamp_map(state.released_npcs, now_sec, 60.0)
  if entity_id then
    state.released_npcs[entity_id] = now_sec
  end
  if vehicle_id then
    state.released_npcs[vehicle_id] = now_sec
  end
  state.recent_releases = state.recent_releases or {}
  state.recent_releases[#state.recent_releases + 1] = {
    entity_id = entity_id,
    vehicle_id = vehicle_id,
    pos = is_valid_pos(pos) and { x = pos.x, y = pos.y, z = pos.z } or nil,
    at = now_sec,
  }
  while #state.recent_releases > 16 do
    table.remove(state.recent_releases, 1)
  end
end

function PatrolRules.record_aim_target(state, target_id, is_threatening, now_sec)
  state.aim_target_history[#state.aim_target_history + 1] = {
    target_id = target_id,
    is_threatening = is_threatening == true,
    at = now_sec,
  }
  while #state.aim_target_history > 8 do
    table.remove(state.aim_target_history, 1)
  end
end

function PatrolRules.evaluate_cp_guard(state, ctx, now_sec, cfg)
  if not cfg or not cfg.Enabled then
    return { should_protect = false, reason = "disabled" }
  end
  if not ctx or ctx.is_host ~= true then
    return { should_protect = false, reason = "guest_not_authorized" }
  end

  PatrolRules.purge_cp_guard_state(state, now_sec, cfg)
  local event_kind = tostring(ctx.event_kind or "")

  if cfg.NoConductPointLoss == true then
    return {
      should_protect = true,
      reason = "sandbox_no_conduct_point_loss",
      force_justified = true,
    }
  end

  if event_kind == "handcuff_illegal_weapon" and cfg.GuardFriskIllegalWeapon then
    local frisk_at = ctx.npc_id and state.frisked_weapon_npcs[ctx.npc_id]
    if is_finite_number(frisk_at) and (now_sec - frisk_at) <= 120.0 then
      return {
        should_protect = true,
        reason = "frisk_illegal_weapon_evidence_present",
        force_justified = true,
      }
    end
  end

  if event_kind == "tow_after_release" and cfg.GuardPostReleaseTow then
    local grace = cfg.PostReleaseTowGraceSec or 20.0
    local rel_at = ctx.entity_id and state.released_npcs[ctx.entity_id]
    if is_finite_number(rel_at) and (now_sec - rel_at) <= grace then
      return {
        should_protect = true,
        reason = "post_release_tow_grace",
        force_justified = true,
      }
    end
    -- Spatial match: match a vehicle towed near a recently released driver/NPC within grace window.
    if is_valid_pos(ctx.vehicle_pos) and type(state.recent_releases) == "table" then
      local radius = is_finite_number(ctx.spatial_radius_cm) and ctx.spatial_radius_cm or POST_RELEASE_SPATIAL_RADIUS_CM
      for i = #state.recent_releases, 1, -1 do
        local rel = state.recent_releases[i]
        if is_finite_number(rel.at) and (now_sec - rel.at) <= grace then
          if is_valid_pos(rel.pos) and distance_xy(rel.pos, ctx.vehicle_pos) <= radius then
            return {
              should_protect = true,
              reason = "post_release_tow_spatial_grace",
              force_justified = true,
            }
          end
        end
      end
    end
  end

  if event_kind == "aim_pedestrian_cross" and cfg.GuardAimPedestrianCross then
    local grace_sec = (cfg.AimCrossGraceMs or 800) / 1000.0
    local hist = state.aim_target_history or {}
    for i = #hist, 1, -1 do
      local sample = hist[i]
      if (now_sec - sample.at) > grace_sec then
        break
      end
      if sample.is_threatening then
        return {
          should_protect = true,
          reason = "pedestrian_crossed_active_threat_line",
          suppress_unjustified_aim = true,
        }
      end
    end
  end

  if event_kind == "self_defense_driver_vehicle" and cfg.GuardSelfDefenseDriverVehicle then
    local veh_rec = ctx.vehicle_id and state.self_defense_vehicles and state.self_defense_vehicles[ctx.vehicle_id]
    if veh_rec and is_finite_number(veh_rec.at) and (now_sec - veh_rec.at) <= 180.0 then
      return {
        should_protect = true,
        reason = "self_defense_driver_vehicle_linked",
        force_justified = true,
      }
    end
    local npc_rec = ctx.npc_id and state.self_defense_npc_to_vehicle and state.self_defense_npc_to_vehicle[ctx.npc_id]
    if npc_rec and is_finite_number(npc_rec.at) and (now_sec - npc_rec.at) <= 180.0 then
      return {
        should_protect = true,
        reason = "self_defense_driver_npc_linked",
        force_justified = true,
      }
    end
  end

  if event_kind == "handcuff_illegal_drugs" and cfg.GuardLegalSearchDrugs then
    local drug_at = ctx.npc_id and state.frisked_drug_npcs and state.frisked_drug_npcs[ctx.npc_id]
    if (is_finite_number(drug_at) and (now_sec - drug_at) <= 120.0) or ctx.has_drug_evidence == true then
      return {
        should_protect = true,
        reason = "legal_search_drug_possession_evidence",
        force_justified = true,
      }
    end
  end

  if event_kind == "handcuff_fentanyl_possession" and cfg.GuardLegalSearchDrugs then
    local drug_at = ctx.npc_id and state.frisked_drug_npcs and state.frisked_drug_npcs[ctx.npc_id]
    if (is_finite_number(drug_at) and (now_sec - drug_at) <= 120.0)
      or ctx.has_drug_evidence == true
      or ctx.was_legally_searched == true
    then
      return {
        should_protect = true,
        reason = "fentanyl_possession_cp_bug_guard",
        force_justified = true,
      }
    end
  end

  if event_kind == "handcuff_dui_heroin_overlap" and cfg.GuardHeroinDuiOverlap then
    local heroin_at = ctx.npc_id and state.heroin_charge_npcs and state.heroin_charge_npcs[ctx.npc_id]
    if (is_finite_number(heroin_at) and (now_sec - heroin_at) <= 4.0)
      or (is_finite_number(state.last_heroin_charge_at) and (now_sec - state.last_heroin_charge_at) <= 3.0)
    then
      return {
        should_protect = true,
        reason = "heroin_possession_dui_overlap_guard",
        force_justified = true,
      }
    end
  end

  if event_kind == "handcuff_open_warrant" and cfg.GuardWarrantAndStolenId then
    return {
      should_protect = true,
      reason = "open_warrant_arrest_justified",
      force_justified = true,
    }
  end

  if event_kind == "handcuff_stolen_id" and cfg.GuardWarrantAndStolenId then
    if ctx.is_using_stolen_id == true then
      return {
        should_protect = true,
        reason = "stolen_id_confirmed",
        force_justified = true,
      }
    end
  end

  if event_kind == "accident_dui_test" and cfg.GuardAccidentDuiAndStolenCar then
    return {
      should_protect = true,
      reason = "accident_dui_test_justified",
      force_justified = true,
    }
  end

  if event_kind == "handcuff_stolen_car" and cfg.GuardAccidentDuiAndStolenCar then
    if ctx.is_reported_stolen == true then
      return {
        should_protect = true,
        reason = "stolen_car_reported_confirmed",
        force_justified = true,
      }
    end
  end

  if event_kind == "taser_last_second_surrender" and cfg.GuardTaserLastSecondSurrender then
    local aim_grace = math.max(1.2, (cfg.AimCrossGraceMs or 800) / 1000.0)
    if state.last_threatening_aim_at and (now_sec - state.last_threatening_aim_at) <= aim_grace then
      return {
        should_protect = true,
        reason = "taser_last_second_surrender_grace",
        force_justified = true,
      }
    end
    if ctx.was_fleeing_or_fighting == true then
      return {
        should_protect = true,
        reason = "taser_target_was_fleeing_or_fighting",
        force_justified = true,
      }
    end
  end

  return { should_protect = false, reason = "legitimate_or_unmatched" }
end

function PatrolRules.mark_cp_protected(state)
  state.protected_count = (state.protected_count or 0) + 1
end

function PatrolRules.record_heroin_possession_charge(state, npc_id, now_sec)
  if not state or not is_finite_number(now_sec) then
    return
  end
  state.heroin_charge_npcs = state.heroin_charge_npcs or {}
  purge_timestamp_map(state.heroin_charge_npcs, now_sec, 30.0)
  state.last_heroin_charge_at = now_sec
  if type(npc_id) == "string" and npc_id ~= "" then
    state.heroin_charge_npcs[npc_id] = now_sec
  end
end

-- ============================================================================
-- 9. QOL-04: Movement QoL (Sprint & Escort Speed Multipliers, Hybrid)
-- ============================================================================

function PatrolRules.compute_scaled_speed(base_speed, multiplier)
  if not is_finite_number(base_speed) or base_speed <= 0 then
    return nil
  end
  if not is_finite_number(multiplier) or multiplier <= 0 then
    return base_speed
  end
  local scaled = base_speed * multiplier
  if not is_finite_number(scaled) or scaled <= 0 then
    return base_speed
  end
  return scaled
end

function PatrolRules.evaluate_movement_speed(ctx, cfg)
  if not cfg or not cfg.Enabled then
    return { should_apply = false, multiplier = 1.0, reason = "disabled" }
  end
  if not ctx then
    return { should_apply = false, multiplier = 1.0, reason = "missing_context" }
  end

  if ctx.is_escorting == true then
    local mult = cfg.EscortSpeedMultiplier or 1.0
    if not is_finite_number(mult) or mult <= 0 or math.abs(mult - 1.0) < 1e-4 then
      return { should_apply = false, multiplier = 1.0, reason = "escort_vanilla" }
    end
    return {
      should_apply = true,
      mode = "escort",
      multiplier = mult,
      target_speed = PatrolRules.compute_scaled_speed(ctx.base_speed, mult),
      apply_to_npc = (cfg.ApplyToEscortedNpc == true) and (ctx.is_host == true),
      reason = "escort_multiplier",
    }
  end

  if ctx.is_sprinting == true then
    local mult = cfg.SprintSpeedMultiplier or 1.0
    if not is_finite_number(mult) or mult <= 0 or math.abs(mult - 1.0) < 1e-4 then
      return { should_apply = false, multiplier = 1.0, reason = "sprint_vanilla" }
    end
    return {
      should_apply = true,
      mode = "sprint",
      multiplier = mult,
      target_speed = PatrolRules.compute_scaled_speed(ctx.base_speed, mult),
      apply_to_npc = false,
      reason = "sprint_multiplier",
    }
  end

  return { should_apply = false, multiplier = 1.0, reason = "normal_walk" }
end

function PatrolRules.evaluate_vehicle_enter_exit_speed(base_play_rate, cfg)
  if not cfg or cfg.Enabled ~= true then
    return { should_apply = false, target_rate = base_play_rate, reason = "disabled" }
  end
  local mult = cfg.VehicleEnterExitSpeedMultiplier or 1.0
  if not is_finite_number(mult) or mult <= 0 or math.abs(mult - 1.0) < 1e-4 then
    return { should_apply = false, target_rate = base_play_rate, reason = "vanilla" }
  end
  local scaled = PatrolRules.compute_scaled_speed(base_play_rate, mult)
  if not scaled then
    return { should_apply = false, target_rate = base_play_rate, reason = "invalid_base_rate" }
  end
  return {
    should_apply = true,
    multiplier = mult,
    target_rate = scaled,
    reason = "fast_vehicle_enter_exit",
  }
end

function PatrolRules.evaluate_escort_sprint_unlock(cfg)
  if not cfg or cfg.Enabled ~= true or cfg.AllowSprintWhileEscorting ~= true then
    return { should_allow = false, npc_sprint_lead_factor = 1.0, reason = "disabled" }
  end
  return {
    should_allow = true,
    npc_sprint_lead_factor = 1.15,
    min_sprint_speed_cms = 638.89,
    reason = "allow_sprint_while_escorting",
  }
end

-- ============================================================================
-- 10. AI-05 / AI-07: Suspect Fix (Lost-Suspect Spam & Stuck NPC Reset)
-- ============================================================================

function PatrolRules.create_suspect_fix_state()
  return {
    handed_over = {},
    handcuffed_npcs = {},
    seen_warrant_personas = {},
    last_handover_at = -1e9,
    active_detain = nil,
    last_reset_at = -1e9,
    suppressed_lost_count = 0,
    reset_count = 0,
    frozen_on_transport_count = 0,
    deduped_warrant_count = 0,
  }
end

function PatrolRules.purge_suspect_fix_state(state, now_sec, cfg)
  if not state or not is_finite_number(now_sec) then
    return
  end
  local ttl = math.max((cfg and cfg.HandoverGraceSec) or 30.0, 60.0)
  purge_timestamp_map(state.handed_over, now_sec, ttl)
  if type(state.handcuffed_npcs) == "table" then
    purge_timestamp_map(state.handcuffed_npcs, now_sec, 600.0)
  end
end

function PatrolRules.mark_suspect_handcuffed(state, suspect_id, now_sec)
  if not state or type(suspect_id) ~= "string" or suspect_id == "" then
    return
  end
  state.handcuffed_npcs = state.handcuffed_npcs or {}
  state.handcuffed_npcs[suspect_id] = is_finite_number(now_sec) and now_sec or 0
end

function PatrolRules.mark_suspect_handed_over(state, suspect_id, now_sec)
  purge_timestamp_map(state.handed_over, now_sec, 60.0)
  if is_finite_number(now_sec) then
    state.last_handover_at = now_sec
  end
  if suspect_id then
    state.handed_over[suspect_id] = now_sec
  end
end

function PatrolRules.should_suppress_lost_suspect(state, suspect_id, now_sec, cfg, ctx)
  if not cfg or not cfg.Enabled then
    return false, "disabled"
  end
  PatrolRules.purge_suspect_fix_state(state, now_sec, cfg)

  -- AI-07b: Never trigger "car thief / wanted suspect escaped" for an already handcuffed suspect.
  if cfg.SuppressEscapedForHandcuffedSuspects == true then
    if ctx and ctx.is_handcuffed == true then
      return true, "suspect_already_handcuffed"
    end
    local cuff_at = suspect_id and state.handcuffed_npcs and state.handcuffed_npcs[suspect_id]
    if is_finite_number(cuff_at) and (now_sec - cuff_at) <= 600.0 then
      return true, "suspect_tracked_handcuffed"
    end
  end

  if not cfg.SuppressLostSuspectAfterHandover then
    return false, "disabled"
  end
  local grace = cfg.HandoverGraceSec or 30.0
  local handed_at = suspect_id and state.handed_over[suspect_id]
  if is_finite_number(handed_at) and (now_sec - handed_at) <= grace then
    return true, "recent_transport_or_ambulance_handover"
  end
  -- Fallback: any recent handover within grace window if suspect_id is unavailable on notification widget.
  if suspect_id == nil then
    if is_finite_number(state.last_handover_at) and (now_sec - state.last_handover_at) <= grace then
      return true, "recent_handover_global_window"
    end
    for _, ts in pairs(state.handed_over) do
      if is_finite_number(ts) and (now_sec - ts) <= grace then
        return true, "recent_handover_global_window"
      end
    end
  end
  return false, "not_handed_over"
end

function PatrolRules.evaluate_freeze_on_transport_arrival(ctx, cfg)
  if not cfg or cfg.Enabled ~= true or cfg.FreezeArrestedNpcOnTransportArrival ~= true then
    return { should_freeze = false, reason = "disabled" }
  end
  if not ctx or ctx.is_host ~= true then
    return { should_freeze = false, reason = "requires_host_authority" }
  end
  if ctx.has_target_npc ~= true then
    return { should_freeze = false, reason = "no_target_npc" }
  end
  return {
    should_freeze = true,
    reason = "arrest_transport_arrived_hold_suspect",
  }
end

function PatrolRules.evaluate_duplicate_warrant_persona(state, ctx, now_sec, cfg)
  if not cfg or cfg.Enabled ~= true or cfg.DeduplicateOpenWarrantPersonas ~= true then
    return { is_duplicate = false, should_clear_warrant = false, reason = "disabled" }
  end
  if not state or not ctx or ctx.has_open_warrant ~= true then
    return { is_duplicate = false, should_clear_warrant = false, reason = "no_open_warrant" }
  end
  local persona_key = type(ctx.persona_key) == "string" and ctx.persona_key or ""
  local npc_id = type(ctx.npc_id) == "string" and ctx.npc_id or ""
  if persona_key == "" or npc_id == "" then
    return { is_duplicate = false, should_clear_warrant = false, reason = "missing_identity" }
  end
  state.seen_warrant_personas = state.seen_warrant_personas or {}
  local existing = state.seen_warrant_personas[persona_key]
  if existing and existing.npc_id ~= npc_id then
    state.deduped_warrant_count = (state.deduped_warrant_count or 0) + 1
    return {
      is_duplicate = true,
      should_clear_warrant = (ctx.is_host == true),
      original_npc_id = existing.npc_id,
      reason = "duplicate_open_warrant_persona",
    }
  end
  state.seen_warrant_personas[persona_key] = {
    npc_id = npc_id,
    at = is_finite_number(now_sec) and now_sec or 0,
  }
  return { is_duplicate = false, should_clear_warrant = false, reason = "first_seen_persona" }
end

function PatrolRules.track_detain_started(state, npc_id, now_sec)
  state.active_detain = {
    npc_id = npc_id,
    started_at = now_sec,
  }
end

function PatrolRules.track_detain_ended(state)
  state.active_detain = nil
end

function PatrolRules.evaluate_suspect_reset(state, ctx, now_sec, cfg)
  if not cfg or not cfg.Enabled then
    return { should_reset = false, reason = "disabled" }
  end
  local cooldown = cfg.ResetNpcCooldownSec or 3.0
  if (now_sec - (state.last_reset_at or -1e9)) < cooldown then
    return { should_reset = false, reason = "cooldown" }
  end

  if ctx and ctx.manual_trigger then
    if not ctx.has_target_npc then
      return { should_reset = false, reason = "no_target_npc" }
    end
    return {
      should_reset = true,
      reason = "manual_npc_reset",
      clear_server_state = ctx.is_host == true,
      clear_local_interaction = true,
    }
  end

  if cfg.AutoResetStuckDetain and state.active_detain and is_finite_number(state.active_detain.started_at) then
    local elapsed = now_sec - state.active_detain.started_at
    if elapsed >= (cfg.DetainStuckTimeoutSec or 12.0) then
      return {
        should_reset = true,
        reason = "detain_interaction_timeout",
        elapsed_sec = elapsed,
        clear_server_state = ctx and ctx.is_host == true or false,
        clear_local_interaction = true,
      }
    end
  end

  return { should_reset = false, reason = "healthy" }
end

function PatrolRules.mark_suspect_reset(state, now_sec)
  state.active_detain = nil
  state.last_reset_at = now_sec
  state.reset_count = (state.reset_count or 0) + 1
end

-- ============================================================================
-- 11. MP-04: Precinct Door Fix (Fail-Closed Streaming Level Safety, Hybrid)
-- ============================================================================

local MANUAL_DOOR_MAX_DISTANCE_CM = 500.0

function PatrolRules.create_precinct_door_state()
  return {
    doors = {},
    last_manual_at = -1e9,
    unlock_count = 0,
    last_streaming_retry_at = -1e9,
    streaming_retry_count = 0,
    last_border_sync_at = {},
    border_sync_count = 0,
  }
end

function PatrolRules.track_precinct_door(state, door_id, now_sec)
  if not door_id then
    return nil
  end
  local entry = state.doors[door_id]
  if not entry then
    entry = {
      id = door_id,
      tracked_at = now_sec,
      entered_at = nil,
      last_attempt_at = -1e9,
      attempt_count = 0,
    }
    state.doors[door_id] = entry
  end
  return entry
end

function PatrolRules.untrack_precinct_door(state, door_id)
  if door_id and state.doors then
    state.doors[door_id] = nil
  end
end

function PatrolRules.mark_door_area_entered(state, door_id, now_sec)
  local entry = PatrolRules.track_precinct_door(state, door_id, now_sec)
  if entry and entry.entered_at == nil then
    entry.entered_at = now_sec
  end
  return entry
end

function PatrolRules.mark_door_area_exited(state, door_id)
  local entry = door_id and state.doors and state.doors[door_id]
  if entry then
    entry.entered_at = nil
  end
end

function PatrolRules.evaluate_precinct_door_recovery(state, door_id, ctx, now_sec, cfg)
  if not cfg or not cfg.Enabled then
    return { should_open = false, reason = "disabled" }
  end
  if not ctx then
    return { should_open = false, reason = "missing_context" }
  end

  -- CRITICAL FAIL-CLOSED SAFETY: never open a precinct door unless interior streaming levels are confirmed loaded.
  if ctx.levels_loaded ~= true then
    return { should_open = false, reason = "interior_levels_not_loaded" }
  end

  local cooldown = cfg.CooldownSec or 3.0
  local entry = door_id and state.doors and state.doors[door_id] or nil
  local is_host = (ctx.is_host == true)

  if ctx.manual_trigger == true then
    if (now_sec - (state.last_manual_at or -1e9)) < cooldown then
      return { should_open = false, reason = "cooldown" }
    end
    local max_dist = is_finite_number(ctx.manual_max_distance_cm) and ctx.manual_max_distance_cm or MANUAL_DOOR_MAX_DISTANCE_CM
    if not is_finite_number(ctx.distance_cm) or ctx.distance_cm > max_dist then
      return { should_open = false, reason = "door_too_far" }
    end
    return {
      should_open = true,
      reason = "manual_door_unstuck",
      is_host = is_host,
    }
  end

  if cfg.AutoRecoverStuckDoor ~= true then
    return { should_open = false, reason = "auto_recover_disabled" }
  end
  if ctx.is_opening ~= false then
    return { should_open = false, reason = "door_opening_or_unknown" }
  end

  local trigger_dist = cfg.TriggerDistanceCm or 350.0
  if not is_finite_number(ctx.distance_cm) or ctx.distance_cm > trigger_dist then
    if entry then
      entry.entered_at = nil
    end
    return { should_open = false, reason = "outside_trigger_distance" }
  end

  entry = PatrolRules.track_precinct_door(state, door_id, now_sec)
  if not entry then
    return { should_open = false, reason = "untracked" }
  end
  if not is_finite_number(entry.entered_at) then
    entry.entered_at = now_sec
    return { should_open = false, reason = "waiting_stuck_delay", elapsed_sec = 0.0 }
  end

  local delay_sec = cfg.StuckDoorDelaySec or 2.5
  local elapsed = now_sec - entry.entered_at
  if elapsed < delay_sec then
    return { should_open = false, reason = "waiting_stuck_delay", elapsed_sec = elapsed }
  end

  if (now_sec - (entry.last_attempt_at or -1e9)) < cooldown then
    return { should_open = false, reason = "cooldown" }
  end

  return {
    should_open = true,
    reason = "stuck_precinct_door_auto",
    elapsed_sec = elapsed,
    is_host = is_host,
  }
end

function PatrolRules.mark_precinct_door_opened(state, door_id, now_sec, is_manual)
  if door_id and state.doors and state.doors[door_id] then
    local entry = state.doors[door_id]
    entry.last_attempt_at = now_sec
    entry.attempt_count = (entry.attempt_count or 0) + 1
    entry.entered_at = nil
  end
  if is_manual then
    state.last_manual_at = now_sec
  end
  state.unlock_count = (state.unlock_count or 0) + 1
end

function PatrolRules.evaluate_precinct_streaming_retry(state, ctx, now_sec, cfg)
  if not cfg or not cfg.Enabled then
    return { should_retry = false, reason = "disabled" }
  end
  if not ctx or ctx.levels_loaded == true then
    return { should_retry = false, reason = "levels_already_loaded" }
  end
  local max_dist = (ctx.manual_trigger == true)
    and (is_finite_number(ctx.manual_max_distance_cm) and ctx.manual_max_distance_cm or MANUAL_DOOR_MAX_DISTANCE_CM)
    or (cfg.TriggerDistanceCm or 350.0)
  if not is_finite_number(ctx.distance_cm) or ctx.distance_cm > max_dist then
    return { should_retry = false, reason = "outside_trigger_distance" }
  end
  local cooldown = cfg.StreamingRetryCooldownSec or 5.0
  if (now_sec - (state.last_streaming_retry_at or -1e9)) < cooldown then
    return { should_retry = false, reason = "streaming_retry_cooldown" }
  end
  return {
    should_retry = true,
    use_host_multicast = (ctx.is_host == true),
    reason = "kick_precinct_interior_streaming",
  }
end

function PatrolRules.mark_precinct_streaming_retried(state, now_sec)
  state.last_streaming_retry_at = now_sec
  state.streaming_retry_count = (state.streaming_retry_count or 0) + 1
end

function PatrolRules.evaluate_border_door_sync(state, booth_id, ctx, now_sec, cfg)
  if not cfg or not cfg.Enabled or cfg.SupportBorderDoors ~= true then
    return { should_sync = false, reason = "disabled" }
  end
  if not booth_id or not ctx or ctx.is_door_open ~= true then
    return { should_sync = false, reason = "door_not_replicated_open" }
  end
  local cooldown = cfg.CooldownSec or 3.0
  local last_at = (state.last_border_sync_at and state.last_border_sync_at[booth_id]) or -1e9
  if (now_sec - last_at) < cooldown then
    return { should_sync = false, reason = "cooldown" }
  end
  return {
    should_sync = true,
    reason = "border_inspection_booth_open_resync",
  }
end

function PatrolRules.evaluate_border_barrier_sync(state, barrier_id, ctx, now_sec, cfg)
  if not cfg or not cfg.Enabled or cfg.SupportBorderBarriers ~= true then
    return { should_sync = false, reason = "disabled" }
  end
  if not barrier_id or not ctx then
    return { should_sync = false, reason = "missing_context" }
  end
  local destroy_mismatch = (type(ctx.is_boom_destroyed) == "boolean")
    and (type(ctx.local_is_boom_destroyed) == "boolean")
    and (ctx.is_boom_destroyed ~= ctx.local_is_boom_destroyed)
  local open_resync = (ctx.is_open == true)
  if not destroy_mismatch and not open_resync then
    return { should_sync = false, reason = "barrier_in_sync" }
  end
  local cooldown = cfg.CooldownSec or 3.0
  local last_at = (state.last_border_sync_at and state.last_border_sync_at[barrier_id]) or -1e9
  if (now_sec - last_at) < cooldown then
    return { should_sync = false, reason = "cooldown" }
  end
  return {
    should_sync = true,
    sync_destroy_state = destroy_mismatch,
    sync_open_state = open_resync,
    reason = destroy_mismatch and "border_barrier_destroy_state_resync" or "border_barrier_open_resync",
  }
end

function PatrolRules.mark_border_object_synced(state, obj_id, now_sec)
  state.last_border_sync_at = state.last_border_sync_at or {}
  purge_timestamp_map(state.last_border_sync_at, now_sec, 120.0)
  if obj_id then
    state.last_border_sync_at[obj_id] = now_sec
  end
  state.border_sync_count = (state.border_sync_count or 0) + 1
end

-- ============================================================================
-- 12. INP-03: Quick Repair + Pause Menu Deadlock Guard (ClientSafe)
-- ============================================================================

function PatrolRules.create_quick_repair_state()
  return {
    quick_repair_active = false,
    started_at = nil,
    ended_at = -1e9,
    last_recovery_at = -1e9,
    blocked_pause_count = 0,
    stuck_recovery_count = 0,
  }
end

function PatrolRules.on_quick_repair_started(state, now_sec)
  state.quick_repair_active = true
  state.started_at = now_sec
end

function PatrolRules.on_quick_repair_ended(state, now_sec)
  state.quick_repair_active = false
  state.started_at = nil
  if is_finite_number(now_sec) then
    state.ended_at = now_sec
  end
end

function PatrolRules.should_block_pause_during_quick_repair(state, now_sec, cfg)
  if not cfg or not cfg.Enabled or cfg.BlockPauseDuringQuickRepair ~= true then
    return { should_block = false, reason = "disabled" }
  end
  if state.quick_repair_active == true and is_finite_number(state.started_at) then
    local window = cfg.QuickRepairGuardWindowSec or 8.0
    local elapsed = now_sec - state.started_at
    if elapsed >= 0 and elapsed <= window then
      return {
        should_block = true,
        reason = "quick_repair_active_window",
        elapsed_sec = elapsed,
      }
    end
  end
  return { should_block = false, reason = "quick_repair_inactive_or_window_elapsed" }
end

function PatrolRules.evaluate_quick_repair_watchdog(state, ctx, now_sec, cfg)
  if not cfg or not cfg.Enabled or cfg.AutoReleaseStuckLocks ~= true then
    return { should_recover = false, reason = "disabled" }
  end
  if (now_sec - (state.last_recovery_at or -1e9)) < 2.0 then
    return { should_recover = false, reason = "cooldown" }
  end

  local is_host = (ctx ~= nil) and (ctx.is_host == true)

  if state.quick_repair_active == true and is_finite_number(state.started_at) then
    local timeout = cfg.QuickRepairStuckTimeoutSec or 15.0
    local elapsed = now_sec - state.started_at
    if elapsed >= timeout then
      return {
        should_recover = true,
        reason = "quick_repair_stuck_timeout",
        elapsed_sec = elapsed,
        cancel_quick_repair = true,
        clear_locks = true,
        clear_garage_occupant = is_host,
      }
    end
  end

  local post_end_elapsed = now_sec - (state.ended_at or -1e9)
  if not state.quick_repair_active and post_end_elapsed >= 1.5 and post_end_elapsed <= 10.0 and ctx then
    if ctx.locked_interaction == true or ctx.driving_lock_active == true or ctx.entering_or_exiting_garage == true then
      return {
        should_recover = true,
        reason = "quick_repair_post_end_lock_stuck",
        cancel_quick_repair = false,
        clear_locks = true,
        clear_garage_occupant = is_host,
      }
    end
  end

  return { should_recover = false, reason = "healthy" }
end

function PatrolRules.mark_quick_repair_pause_blocked(state)
  state.blocked_pause_count = (state.blocked_pause_count or 0) + 1
end

function PatrolRules.mark_quick_repair_recovered(state, now_sec)
  state.quick_repair_active = false
  state.started_at = nil
  state.last_recovery_at = now_sec
  state.stuck_recovery_count = (state.stuck_recovery_count or 0) + 1
end

-- ============================================================================
-- 13. ACC-01 / ACC-02: Accident Fixes (Officer Tow Fallback, Winch & Report Link, HostAuthoritative)
-- ============================================================================

local MAX_ACCIDENT_REPORT_LINKS = 64

function PatrolRules.create_accident_fix_state()
  return {
    npc_to_site = {},
    last_rescue_at = -1e9,
    tow_fallback_count = 0,
    winch_relax_count = 0,
    report_rescue_count = 0,
  }
end

function PatrolRules.compute_winch_distance(base_distance, multiplier)
  if not is_finite_number(base_distance) or base_distance <= 0 then
    return nil
  end
  if not is_finite_number(multiplier) or multiplier <= 0 then
    return base_distance
  end
  local scaled = base_distance * multiplier
  if not is_finite_number(scaled) or scaled <= 0 then
    return base_distance
  end
  return scaled
end

function PatrolRules.evaluate_tow_officer_fallback(ctx, cfg)
  if not cfg or not cfg.Enabled or cfg.AllowOfficerTowFallback ~= true then
    return { should_enable_fallback = false, reason = "disabled" }
  end
  if not ctx or ctx.is_host ~= true then
    return { should_enable_fallback = false, reason = "guest_not_authorized" }
  end
  return {
    should_enable_fallback = true,
    reason = "officer_tow_fallback_enabled",
  }
end

function PatrolRules.evaluate_winch_distance_relax(base_distance, ctx, cfg)
  if not cfg or not cfg.Enabled or cfg.RelaxWinchDistance ~= true then
    return { should_apply = false, reason = "disabled" }
  end
  if not ctx or ctx.is_host ~= true then
    return { should_apply = false, reason = "guest_not_authorized" }
  end
  local mult = cfg.WinchMaxDistanceMultiplier or 1.0
  if not is_finite_number(mult) or mult <= 0 or math.abs(mult - 1.0) < 1e-4 then
    return { should_apply = false, reason = "winch_vanilla" }
  end
  local target = PatrolRules.compute_winch_distance(base_distance, mult)
  if not target then
    return { should_apply = false, reason = "invalid_base_distance" }
  end
  return {
    should_apply = true,
    target_distance = target,
    multiplier = mult,
    reason = "winch_distance_relaxed",
  }
end

function PatrolRules.purge_accident_report_links(state, now_sec, cfg)
  if not state or type(state.npc_to_site) ~= "table" or not is_finite_number(now_sec) then
    return
  end
  local ttl = (cfg and is_finite_number(cfg.ReportLinkCacheTtlSec)) and cfg.ReportLinkCacheTtlSec or 300.0
  purge_timestamp_map(state.npc_to_site, now_sec, ttl)

  local count = 0
  local oldest_id = nil
  local oldest_at = math.huge
  for id, entry in pairs(state.npc_to_site) do
    count = count + 1
    local ts = (type(entry) == "table" and is_finite_number(entry.at)) and entry.at or -1e9
    if ts < oldest_at then
      oldest_at = ts
      oldest_id = id
    end
  end
  while count > MAX_ACCIDENT_REPORT_LINKS and oldest_id ~= nil do
    state.npc_to_site[oldest_id] = nil
    count = count - 1
    oldest_id = nil
    oldest_at = math.huge
    for id, entry in pairs(state.npc_to_site) do
      local ts = (type(entry) == "table" and is_finite_number(entry.at)) and entry.at or -1e9
      if ts < oldest_at then
        oldest_at = ts
        oldest_id = id
      end
    end
  end
end

function PatrolRules.cache_accident_report_link(state, npc_id, site_id, now_sec, cfg)
  if not state or not npc_id or not site_id or not is_finite_number(now_sec) then
    return false
  end
  state.npc_to_site = state.npc_to_site or {}
  PatrolRules.purge_accident_report_links(state, now_sec, cfg)
  state.npc_to_site[npc_id] = {
    site_id = site_id,
    at = now_sec,
    report_given = false,
  }
  return true
end

function PatrolRules.mark_accident_report_given(state, npc_id, now_sec)
  if not state or not npc_id or type(state.npc_to_site) ~= "table" then
    return
  end
  local entry = state.npc_to_site[npc_id]
  if type(entry) == "table" then
    entry.report_given = true
    if is_finite_number(now_sec) then
      entry.given_at = now_sec
    end
  end
end

function PatrolRules.plan_accident_report_rescue(state, ctx, now_sec, cfg)
  if not cfg or not cfg.Enabled or cfg.PreserveAccidentReportLink ~= true then
    return { should_rescue = false, reason = "disabled" }
  end
  if not ctx or ctx.is_host ~= true then
    return { should_rescue = false, reason = "guest_not_authorized" }
  end
  local cooldown = cfg.ReportRescueCooldownSec or 3.0
  if (now_sec - (state.last_rescue_at or -1e9)) < cooldown then
    return { should_rescue = false, reason = "cooldown" }
  end

  PatrolRules.purge_accident_report_links(state, now_sec, cfg)

  if ctx.target_npc_id and state.npc_to_site[ctx.target_npc_id] then
    local target_entry = state.npc_to_site[ctx.target_npc_id]
    if target_entry.report_given ~= true then
      return {
        should_rescue = true,
        npc_id = ctx.target_npc_id,
        site_id = target_entry.site_id or ctx.nearest_site_id,
        reason = "cached_target_driver_pending_report",
      }
    end
  end

  local best_npc = nil
  local best_site = nil
  local best_at = -1e9
  for npc_id, entry in pairs(state.npc_to_site or {}) do
    if type(entry) == "table" and entry.report_given ~= true and is_finite_number(entry.at) then
      local matches_site = (ctx.nearest_site_id ~= nil and entry.site_id == ctx.nearest_site_id)
      local score = entry.at + (matches_site and 1000.0 or 0.0)
      if score > best_at then
        best_at = score
        best_npc = npc_id
        best_site = entry.site_id
      end
    end
  end

  if not best_npc then
    return { should_rescue = false, reason = "no_pending_accident_driver" }
  end

  return {
    should_rescue = true,
    npc_id = best_npc,
    site_id = best_site or ctx.nearest_site_id,
    reason = "cached_driver_pending_report",
  }
end

function PatrolRules.mark_accident_report_rescued(state, npc_id, now_sec)
  PatrolRules.mark_accident_report_given(state, npc_id, now_sec)
  state.last_rescue_at = now_sec
  state.report_rescue_count = (state.report_rescue_count or 0) + 1
end

-- ============================================================================
-- 14. QOL-07: Callout Category Filter (HostAuthoritative)
-- ============================================================================

function PatrolRules.has_any_callout_category_disabled(cfg)
  if not cfg or cfg.Enabled ~= true then
    return false
  end
  return cfg.AllowAccidents == false
    or cfg.AllowCrimes == false
    or cfg.AllowTraffic == false
    or cfg.AllowDrugs == false
    or cfg.AllowDisorder == false
    or cfg.AllowFirstAid == false
    or cfg.AllowBorder == false
end

function PatrolRules.classify_callout_category(name)
  if type(name) ~= "string" or name == "" then
    return "Unknown"
  end
  local lower = string.lower(name)

  if lower:find("border", 1, true)
    or lower:find("humaninspection", 1, true)
    or lower:find("primaryinspection", 1, true)
    or lower:find("secondaryinspection", 1, true)
    or lower:find("weighstation", 1, true)
  then
    return "Border"
  end

  if lower:find("criticallyinjured", 1, true)
    or lower:find("performcpr", 1, true)
    or lower:find("firstaid", 1, true)
    or lower:find("cpr", 1, true)
  then
    return "FirstAid"
  end

  if lower:find("drugdealer", 1, true) or lower:find("drug", 1, true) then
    return "Drugs"
  end

  if lower:find("accident", 1, true) or lower:find("crashed", 1, true) then
    return "Accidents"
  end

  if lower:find("domesticdisturbance", 1, true)
    or lower:find("noisecomplaint", 1, true)
    or lower:find("publicdisorder", 1, true)
    or lower:find("vagrancy", 1, true)
    or lower:find("vagrant", 1, true)
    or lower:find("graffiti", 1, true)
    or lower:find("vandalism", 1, true)
    or lower:find("destroyedproperty", 1, true)
  then
    return "Disorder"
  end

  if lower:find("trafficstop", 1, true)
    or lower:find("interceptingcriminaldriver", 1, true)
    or lower:find("roadmaintenance", 1, true)
    or lower:find("mechanicalfailure", 1, true)
    or lower:find("fleeingnpv", 1, true)
    or lower:find("wantednpv", 1, true)
    or lower:find("suspiciousdriver", 1, true)
    or lower:find("roadblock", 1, true)
  then
    return "Traffic"
  end

  if lower:find("crime", 1, true)
    or lower:find("assault", 1, true)
    or lower:find("robbery", 1, true)
    or lower:find("walletthief", 1, true)
    or lower:find("carnapping", 1, true)
    or lower:find("armedcriminal", 1, true)
    or lower:find("wantednpc", 1, true)
    or lower:find("openwarrant", 1, true)
    or lower:find("stolenvehicle", 1, true)
    or lower:find("transportarrestee", 1, true)
  then
    return "Crimes"
  end

  return "Unknown"
end

function PatrolRules.should_filter_callout(category, is_host, cfg)
  if not cfg or cfg.Enabled ~= true then
    return false, "disabled"
  end
  if is_host ~= true then
    return false, "guest_not_authorized"
  end
  local flag_map = {
    Accidents = cfg.AllowAccidents,
    Crimes = cfg.AllowCrimes,
    Traffic = cfg.AllowTraffic,
    Drugs = cfg.AllowDrugs,
    Disorder = cfg.AllowDisorder,
    FirstAid = cfg.AllowFirstAid,
    Border = cfg.AllowBorder,
  }
  local allowed = flag_map[category]
  if allowed == false then
    return true, "category_disabled:" .. tostring(category)
  end
  return false, "allowed"
end

-- ============================================================================
-- 15. QOL-09: Direct Backup Hotkeys (Tow, Arrest Transport, Ambulance, HostAuthoritative)
-- ============================================================================

local VALID_BACKUP_KINDS = {
  Tow = true,
  Transport = true,
  Ambulance = true,
}

function PatrolRules.create_backup_hotkeys_state()
  return {
    last_trigger_at = -1e9,
    trigger_count = 0,
    last_kind = nil,
  }
end

function PatrolRules.evaluate_backup_hotkey(state, kind, ctx, now_sec, cfg)
  if not cfg or cfg.Enabled ~= true then
    return { should_activate = false, reason = "disabled" }
  end
  if not ctx or ctx.is_host ~= true then
    return { should_activate = false, reason = "guest_not_authorized" }
  end
  if not VALID_BACKUP_KINDS[kind] then
    return { should_activate = false, reason = "invalid_backup_kind" }
  end
  local cooldown = cfg.CooldownSec or 3.0
  if (now_sec - (state.last_trigger_at or -1e9)) < cooldown then
    return { should_activate = false, reason = "cooldown" }
  end
  return {
    should_activate = true,
    kind = kind,
    reason = "backup_hotkey_allowed",
  }
end

function PatrolRules.mark_backup_hotkey_triggered(state, kind, now_sec)
  state.last_trigger_at = now_sec
  state.last_kind = kind
  state.trigger_count = (state.trigger_count or 0) + 1
end

-- ============================================================================
-- 16. SHF-03 & SHF-06: Shift QoL (Duration Selector UI Sync & Missing Patrol Car Garage Recovery)
-- ============================================================================

function PatrolRules.evaluate_shift_duration_selector(ctx, cfg)
  if not cfg or cfg.Enabled ~= true or cfg.FixDurationSelector ~= true then
    return { should_resync = false, reason = "disabled" }
  end
  if not ctx then
    return { should_resync = false, reason = "missing_context" }
  end
  local preset_count = is_finite_number(ctx.preset_count) and math.floor(ctx.preset_count) or 0
  if preset_count < 1 then
    return { should_resync = false, reason = "no_duration_presets" }
  end
  local max_idx = preset_count - 1

  local raw_pref = (ctx.is_foot_patrol == true) and ctx.foot_idx or ctx.car_idx
  local pref_invalid = (not is_finite_number(raw_pref)) or raw_pref < 0 or raw_pref > max_idx
  local clamped_pref = is_finite_number(raw_pref) and math.max(0, math.min(max_idx, math.floor(raw_pref))) or 0

  local cur_idx = ctx.current_idx
  local cur_invalid = (not is_finite_number(cur_idx)) or cur_idx < 0 or cur_idx > max_idx
  local cur_desynced = (not cur_invalid) and (not pref_invalid) and (math.floor(cur_idx) ~= clamped_pref)

  if cur_invalid or pref_invalid or cur_desynced then
    return {
      should_resync = true,
      target_idx = clamped_pref,
      fix_preferred_idx = pref_invalid,
      reason = cur_invalid and "selector_index_out_of_range"
        or (pref_invalid and "preferred_index_out_of_range" or "selector_desynced_from_preferred"),
    }
  end

  return { should_resync = false, target_idx = math.floor(cur_idx), reason = "selector_synced" }
end

function PatrolRules.evaluate_missing_patrol_car_recovery(ctx, cfg)
  if not cfg or cfg.Enabled ~= true or cfg.RecoverMissingPatrolCar ~= true then
    return { should_clear_garage = false, reason = "disabled" }
  end
  if not ctx or ctx.is_host ~= true then
    return { should_clear_garage = false, reason = "guest_not_authorized" }
  end
  if ctx.is_foot_patrol == true then
    return { should_clear_garage = false, reason = "foot_patrol_no_car_expected" }
  end
  if ctx.has_patrol_car == true then
    return { should_clear_garage = false, reason = "patrol_car_present" }
  end
  return {
    should_clear_garage = true,
    reason = (ctx.has_garage_occupant == true) and "stale_garage_occupant_blocking_spawn" or "no_patrol_car_detected_at_shift_start",
  }
end

-- ============================================================================
-- 17. ARR-02 / QOL-06: CuffedDUI (Opt-in, Auto-Disables If Third-Party Mod Present, HostAuthoritative)
-- ============================================================================

local VALID_DUI_TESTS = {
  Alcohol = true,
  Drug = true,
}

function PatrolRules.create_cuffed_dui_state()
  return {
    last_test_at = -1e9,
    test_count = 0,
    auto_disabled_by_third_party = false,
    detected_third_party = nil,
  }
end

function PatrolRules.detect_third_party_cuffed_dui_in_mods_txt(content)
  if type(content) ~= "string" or content == "" then
    return nil
  end
  for line in (content .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local stripped = line:gsub("^%s+", ""):gsub("%s+$", "")
    if stripped ~= "" and stripped:sub(1, 1) ~= ";" and stripped:sub(1, 1) ~= "#" then
      local mod_name, flag = stripped:match("^([^:]+):%s*(%d+)")
      if mod_name and tonumber(flag) == 1 then
        local trimmed = mod_name:gsub("^%s+", ""):gsub("%s+$", "")
        local norm = string.lower(trimmed):gsub("[%s_%-]+", "")
        if norm == "cuffeddui" then
          return trimmed
        end
      end
    end
  end
  return nil
end

function PatrolRules.evaluate_cuffed_dui_request(state, test_kind, ctx, now_sec, cfg)
  if not cfg or cfg.Enabled ~= true then
    return { should_activate = false, reason = "disabled" }
  end
  if state and state.auto_disabled_by_third_party == true then
    return { should_activate = false, reason = "third_party_mod_present" }
  end
  if not ctx or ctx.is_host ~= true then
    return { should_activate = false, reason = "guest_not_authorized" }
  end
  if not VALID_DUI_TESTS[test_kind] then
    return { should_activate = false, reason = "invalid_dui_test_kind" }
  end
  local cooldown = cfg.CooldownSec or 3.0
  if (now_sec - ((state and state.last_test_at) or -1e9)) < cooldown then
    return { should_activate = false, reason = "cooldown" }
  end
  local max_dist = is_finite_number(cfg.MaxDistanceCm) and cfg.MaxDistanceCm or 350.0
  if ctx.target_distance_cm ~= nil then
    if not is_finite_number(ctx.target_distance_cm) or ctx.target_distance_cm > max_dist then
      return { should_activate = false, reason = "target_too_far" }
    end
  end
  return {
    should_activate = true,
    test_kind = test_kind,
    reason = "cuffed_dui_allowed",
  }
end

function PatrolRules.mark_cuffed_dui_triggered(state, now_sec)
  state.last_test_at = now_sec
  state.test_count = (state.test_count or 0) + 1
end

-- ============================================================================
-- 18. MP-03 / MP-02: CoopSyncFix (BackgroundCheck, ALPR, Vehicle Fire, Ragdoll Resync)
-- ============================================================================

function PatrolRules.create_coop_sync_state()
  return {
    last_bg_client_sync_at = -1e9,
    last_bg_host_sync_at = -1e9,
    last_alpr_sync_at = -1e9,
    last_fire_sync_at = {},
    last_ragdoll_sync_at = {},
    bg_sync_count = 0,
    alpr_sync_count = 0,
    fire_sync_count = 0,
    ragdoll_sync_count = 0,
  }
end

function PatrolRules.evaluate_background_check_sync(state, ctx, now_sec, cfg)
  if not cfg or cfg.Enabled ~= true or cfg.FixBackgroundCheckSync ~= true then
    return { should_sync = false, reason = "disabled" }
  end
  if not ctx then
    return { should_sync = false, reason = "missing_context" }
  end
  local cooldown = cfg.SyncCooldownSec or 2.0

  if ctx.side == "host_propagate" then
    if ctx.is_host ~= true or ctx.is_coop ~= true then
      return { should_sync = false, reason = "host_coop_required" }
    end
    if (now_sec - (state.last_bg_host_sync_at or -1e9)) < cooldown then
      return { should_sync = false, reason = "cooldown" }
    end
    return {
      should_sync = true,
      action = "propagate_client_relevancy",
      reason = "host_history_entry_updated_in_coop",
    }
  end

  if (now_sec - (state.last_bg_client_sync_at or -1e9)) < cooldown then
    return { should_sync = false, reason = "cooldown" }
  end
  local first_ms = is_finite_number(cfg.BackgroundCheckRefreshDelayMs) and math.floor(cfg.BackgroundCheckRefreshDelayMs) or 250
  local second_ms = is_finite_number(cfg.BackgroundCheckSecondRefreshDelayMs) and math.floor(cfg.BackgroundCheckSecondRefreshDelayMs) or 800
  return {
    should_sync = true,
    action = "request_relevancy_and_refresh",
    first_delay_ms = math.max(50, first_ms),
    second_delay_ms = math.max(100, second_ms),
    reason = "background_check_client_sync",
  }
end

function PatrolRules.mark_background_check_synced(state, side, now_sec)
  if side == "host_propagate" then
    state.last_bg_host_sync_at = now_sec
  else
    state.last_bg_client_sync_at = now_sec
  end
  state.bg_sync_count = (state.bg_sync_count or 0) + 1
end

function PatrolRules.evaluate_alpr_client_sync(state, ctx, now_sec, cfg)
  if not cfg or cfg.Enabled ~= true or cfg.FixAlprClientSync ~= true then
    return { should_sync = false, reason = "disabled" }
  end
  if not ctx then
    return { should_sync = false, reason = "missing_context" }
  end
  local cooldown = cfg.SyncCooldownSec or 2.0
  if (now_sec - (state.last_alpr_sync_at or -1e9)) < cooldown then
    return { should_sync = false, reason = "cooldown" }
  end
  return {
    should_sync = true,
    should_activate_comp = (ctx.has_alpr_comp == true),
    should_refresh_ui = (ctx.has_alpr_widget == true),
    reason = (ctx.is_coop == true and ctx.is_host ~= true) and "coop_guest_alpr_resync" or "alpr_seat_change_resync",
  }
end

function PatrolRules.mark_alpr_synced(state, now_sec)
  state.last_alpr_sync_at = now_sec
  state.alpr_sync_count = (state.alpr_sync_count or 0) + 1
end

function PatrolRules.evaluate_vehicle_fire_resync(state, fire_id, ctx, now_sec, cfg)
  if not cfg or cfg.Enabled ~= true or cfg.ResyncVehicleFire ~= true then
    return { should_sync = false, reason = "disabled" }
  end
  if not fire_id or not ctx or not is_finite_number(ctx.hp) then
    return { should_sync = false, reason = "missing_fire_hp" }
  end
  local cooldown = math.min(cfg.SyncCooldownSec or 2.0, 1.0)
  local last_at = (state.last_fire_sync_at and state.last_fire_sync_at[fire_id]) or -1e9
  if (now_sec - last_at) < cooldown then
    return { should_sync = false, reason = "cooldown" }
  end
  if ctx.hp > 0 then
    return {
      should_sync = true,
      action = "activate_fire",
      reason = "replicated_fire_hp_positive",
    }
  end
  return {
    should_sync = true,
    action = "activate_smoke",
    reason = "replicated_fire_extinguished",
  }
end

function PatrolRules.mark_vehicle_fire_synced(state, fire_id, now_sec)
  state.last_fire_sync_at = state.last_fire_sync_at or {}
  purge_timestamp_map(state.last_fire_sync_at, now_sec, 120.0)
  if fire_id then
    state.last_fire_sync_at[fire_id] = now_sec
  end
  state.fire_sync_count = (state.fire_sync_count or 0) + 1
end

function PatrolRules.evaluate_ragdoll_resync(state, npc_id, ctx, now_sec, cfg)
  if not cfg or cfg.Enabled ~= true or cfg.ResyncRagdollNpc ~= true then
    return { should_resync = false, reason = "disabled" }
  end
  if not npc_id or not ctx then
    return { should_resync = false, reason = "missing_context" }
  end
  if ctx.is_ragdolling == true then
    return { should_resync = false, reason = "still_ragdolling" }
  end
  local cooldown = cfg.SyncCooldownSec or 2.0
  local last_at = (state.last_ragdoll_sync_at and state.last_ragdoll_sync_at[npc_id]) or -1e9
  if (now_sec - last_at) < cooldown then
    return { should_resync = false, reason = "cooldown" }
  end

  local max_drift = is_finite_number(cfg.RagdollMaxDriftCm) and cfg.RagdollMaxDriftCm or 150.0
  local needs_visibility = (ctx.mesh_hidden == true)
  local needs_reattach = is_finite_number(ctx.drift_cm) and (ctx.drift_cm > max_drift)

  if not needs_visibility and not needs_reattach then
    return { should_resync = false, reason = "ragdoll_mesh_in_sync" }
  end

  return {
    should_resync = true,
    needs_visibility = needs_visibility,
    needs_reattach = needs_reattach,
    reason = needs_reattach and "ragdoll_mesh_drifted_from_capsule" or "ragdoll_mesh_hidden_in_game",
  }
end

function PatrolRules.mark_ragdoll_synced(state, npc_id, now_sec)
  state.last_ragdoll_sync_at = state.last_ragdoll_sync_at or {}
  purge_timestamp_map(state.last_ragdoll_sync_at, now_sec, 120.0)
  if npc_id then
    state.last_ragdoll_sync_at[npc_id] = now_sec
  end
  state.ragdoll_sync_count = (state.ragdoll_sync_count or 0) + 1
end

function PatrolRules.evaluate_coop_points_sharing(state, ctx, now_sec, cfg)
  if not cfg or cfg.Enabled ~= true or cfg.SharePointsAtAnyDistance ~= true then
    return { should_sync = false, reason = "disabled" }
  end
  local player_count = (ctx and tonumber(ctx.player_count)) or 1
  if player_count < 2 and not (ctx and ctx.force_expand_only == true) then
    return { should_sync = false, reason = "solo_session" }
  end
  local cooldown = math.min(cfg.SyncCooldownSec or 2.0, 1.0)
  if not (ctx and ctx.force_expand_only == true) and (now_sec - (state.last_points_sync_at or -1e9)) < cooldown then
    return { should_sync = false, reason = "cooldown" }
  end
  return {
    should_sync = true,
    should_expand_distances = true,
    should_join_all_players = (player_count >= 2),
    target_distance_m = 1000000.0,
    reason = (player_count >= 2) and "coop_share_points_any_distance" or "expand_encounter_distances",
  }
end

function PatrolRules.mark_coop_points_synced(state, now_sec)
  state.last_points_sync_at = now_sec
  state.points_sync_count = (state.points_sync_count or 0) + 1
end

-- ============================================================================
-- 17. QOL-10: In-game Loaded Indicator (pure formatting & visibility state)
-- ============================================================================

function PatrolRules.create_loaded_indicator_state()
  return {
    shown_at = nil,
    last_world = nil,
    last_applied_text = nil,
    is_visible = false,
  }
end

function PatrolRules.format_version_stamp(base_text, mod_name, mod_version)
  local tag = string.format("%s v%s", tostring(mod_name or "PatrolFixAndQoL"), tostring(mod_version or "0.0.0"))
  local base = tostring(base_text or "")
  if base == "" then
    return tag
  end
  if base:find(tostring(mod_name or "PatrolFixAndQoL"), 1, true) ~= nil then
    return base
  end
  return base .. " | " .. tag
end

function PatrolRules.format_loaded_indicator_text(mod_name, mod_version, role, active_modules)
  local name = tostring(mod_name or "PatrolFixAndQoL")
  local ver = tostring(mod_version or "0.0.0")
  local count = math.max(0, math.floor(tonumber(active_modules) or 0))
  local role_str = tostring(role or "")
  if role_str ~= "" and role_str ~= "Unknown" then
    if count > 0 then
      return string.format("%s v%s [%s | %d ON]", name, ver, role_str, count)
    end
    return string.format("%s v%s [%s]", name, ver, role_str)
  end
  if count > 0 then
    return string.format("%s v%s [%d ON]", name, ver, count)
  end
  return string.format("%s v%s [ON]", name, ver)
end

function PatrolRules.evaluate_loaded_indicator(state, ctx, now_sec, general_cfg)
  if not general_cfg or general_cfg.ShowLoadedIndicator ~= true then
    return { should_show = false, reason = "indicator_disabled" }
  end
  local mode = tostring(general_cfg.IndicatorMode or "permanent")
  local world_id = (ctx and ctx.world_id) or nil
  if world_id ~= nil and world_id ~= "" and world_id ~= state.last_world then
    state.last_world = world_id
    state.shown_at = now_sec
  end
  if state.shown_at == nil then
    state.shown_at = now_sec
  end
  if mode == "temporary" then
    local duration = is_finite_number(general_cfg.IndicatorDurationSec) and general_cfg.IndicatorDurationSec or 8.0
    if (now_sec - state.shown_at) >= duration then
      return { should_show = false, reason = "temporary_duration_elapsed" }
    end
    return { should_show = true, reason = "temporary_active" }
  end
  return { should_show = true, reason = "permanent_active" }
end

-- ============================================================================
-- 18. SHF-07 / MP-05: Loading Screen & Infinite Coop Wait Guard
-- ============================================================================

function PatrolRules.create_loading_guard_state()
  return {
    loading_active = false,
    loading_started_at = nil,
    loading_kind = nil,
    last_recovery_at = -1e9,
    recovery_count = 0,
    attempt_count_current = 0,
  }
end

function PatrolRules.on_loading_started(state, kind, now_sec)
  if not state.loading_active then
    state.loading_active = true
    state.loading_started_at = now_sec
    state.attempt_count_current = 0
  end
  state.loading_kind = kind or state.loading_kind or "loading_screen"
end

function PatrolRules.on_loading_ended(state)
  state.loading_active = false
  state.loading_started_at = nil
  state.loading_kind = nil
  state.attempt_count_current = 0
end

function PatrolRules.evaluate_infinite_loading(state, ctx, now_sec, cfg)
  if not cfg or cfg.Enabled ~= true then
    return { should_recover = false, reason = "disabled" }
  end
  local cooldown = cfg.RecoveryCooldownSec or 5.0
  if (now_sec - (state.last_recovery_at or -1e9)) < cooldown then
    return { should_recover = false, reason = "cooldown" }
  end

  if ctx and ctx.manual_trigger == true then
    return {
      should_recover = true,
      reason = "manual_loading_escape",
      dismiss_loading_screen = true,
      dismiss_async_wait = cfg.UnblockAsyncWaitPopup == true,
      flush_level_streaming = true,
      restore_input = false,
      restore_input_if_dismissed = true,
    }
  end

  if cfg.AutoRecoverInfiniteLoading ~= true then
    return { should_recover = false, reason = "auto_disabled" }
  end

  local is_stuck_ui = (ctx ~= nil) and (
    ctx.loading_screen_shown == true
    or ctx.async_wait_active == true
    or ctx.spinner_active == true
    or ctx.coop_client_wait == true
  )
  if not is_stuck_ui then
    PatrolRules.on_loading_ended(state)
    return { should_recover = false, reason = "not_loading" }
  end

  if not state.loading_active or not is_finite_number(state.loading_started_at) then
    PatrolRules.on_loading_started(state, (ctx and ctx.kind) or "loading_screen", now_sec)
    return { should_recover = false, reason = "loading_timer_started" }
  end

  local max_retries = is_finite_number(cfg.MaxAutoRetries) and math.max(1, math.floor(cfg.MaxAutoRetries)) or 3
  if (state.attempt_count_current or 0) >= max_retries then
    return { should_recover = false, reason = "max_retries_reached" }
  end

  local timeout = is_finite_number(cfg.InfiniteLoadingTimeoutSec) and cfg.InfiniteLoadingTimeoutSec or 35.0
  local elapsed = now_sec - state.loading_started_at
  local streaming_busy = (ctx ~= nil) and (ctx.world_streaming_busy == true)
  local hard_cap = timeout * 2.0

  if elapsed < timeout then
    return { should_recover = false, reason = "loading_in_progress", elapsed_sec = elapsed }
  end
  if streaming_busy and elapsed < hard_cap then
    return { should_recover = false, reason = "level_streaming_still_busy", elapsed_sec = elapsed }
  end

  return {
    should_recover = true,
    reason = streaming_busy and "infinite_loading_hard_cap" or "infinite_loading_timeout",
    elapsed_sec = elapsed,
    dismiss_loading_screen = true,
    dismiss_async_wait = cfg.UnblockAsyncWaitPopup == true,
    flush_level_streaming = true,
    restore_input = false,
    restore_input_if_dismissed = true,
  }
end

function PatrolRules.mark_loading_recovered(state, now_sec, succeeded)
  state.last_recovery_at = now_sec
  if succeeded == true then
    state.loading_active = false
    state.loading_started_at = nil
    state.loading_kind = nil
    state.attempt_count_current = 0
    state.recovery_count = (state.recovery_count or 0) + 1
  else
    state.attempt_count_current = (state.attempt_count_current or 0) + 1
  end
end

-- ============================================================================
-- 19. QOL-11: Responsive Dialogue & Shift End Report Skip
-- ============================================================================

function PatrolRules.create_dialogue_skip_state()
  return {
    last_skip_at = -1e9,
    skip_count = 0,
    report_skip_count = 0,
  }
end

function PatrolRules.evaluate_dialogue_skip(state, ctx, now_sec, cfg)
  if not cfg or cfg.Enabled ~= true then
    return { should_skip_dialogue = false, should_skip_report = false, reason = "disabled" }
  end
  local cooldown = is_finite_number(cfg.SkipCooldownSec) and cfg.SkipCooldownSec or 0.25
  if (now_sec - (state.last_skip_at or -1e9)) < cooldown then
    return { should_skip_dialogue = false, should_skip_report = false, reason = "cooldown" }
  end

  local report_active = (ctx ~= nil) and (ctx.shift_report_active == true)
  local manual = (ctx ~= nil) and (ctx.manual_trigger == true)
  local dialogue_active = (ctx ~= nil) and (ctx.dialogue_playing == true or ctx.skip_requested == true)

  if report_active and cfg.FastSkipShiftReport == true and (manual or (ctx and ctx.report_skip == true)) then
    return {
      should_skip_dialogue = false,
      should_skip_report = true,
      reason = manual and "manual_shift_report_skip" or "fast_shift_report_skip",
    }
  end

  if manual or dialogue_active then
    return {
      should_skip_dialogue = true,
      should_skip_report = false,
      should_stop_audio = cfg.StopAudioOnSkip == true,
      should_finish_playback = true,
      use_cheat_fallback = true,
      reason = manual and "manual_dialogue_force_skip" or "responsive_dialogue_skip",
    }
  end

  return { should_skip_dialogue = false, should_skip_report = false, reason = "no_active_dialogue" }
end

function PatrolRules.mark_dialogue_skipped(state, now_sec, is_report)
  state.last_skip_at = now_sec
  if is_report then
    state.report_skip_count = (state.report_skip_count or 0) + 1
  else
    state.skip_count = (state.skip_count or 0) + 1
  end
end

-- ============================================================================
-- 20. QOL-12: Driving HUD & First-Person Camera QoL (ClientSafe)
-- ============================================================================

function PatrolRules.create_driving_hud_state()
  return {
    user_minimap_hidden = false,
    last_toggle_at = -1e9,
    minimap_restore_count = 0,
    speedo_restore_count = 0,
  }
end

function PatrolRules.toggle_minimap_user_override(state, now_sec)
  state.user_minimap_hidden = not (state.user_minimap_hidden == true)
  if is_finite_number(now_sec) then
    state.last_toggle_at = now_sec
  end
  return state.user_minimap_hidden
end

function PatrolRules.evaluate_minimap_visibility(state, ctx, cfg)
  if not cfg or cfg.Enabled ~= true then
    return { action = "none", reason = "disabled" }
  end
  if state and state.user_minimap_hidden == true then
    return { action = "hide", reason = "user_toggled_hidden" }
  end
  if ctx and ctx.manual_restore == true then
    return { action = "show", reason = "user_toggled_visible" }
  end
  if cfg.ShowMinimapInFirstPerson == true and ctx and ctx.in_vehicle == true then
    return { action = "show", reason = "keep_minimap_in_first_person" }
  end
  return { action = "none", reason = "vanilla" }
end

function PatrolRules.evaluate_speedometer_visibility(ctx, cfg)
  if not cfg or cfg.Enabled ~= true or cfg.ShowSpeedometerInFirstPerson ~= true then
    return { should_show = false, reason = "disabled" }
  end
  if ctx and ctx.in_vehicle == true then
    return { should_show = true, reason = "keep_speedometer_in_first_person" }
  end
  return { should_show = false, reason = "not_in_vehicle" }
end

function PatrolRules.evaluate_camera_auto_recenter(cfg)
  if not cfg or cfg.Enabled ~= true then
    return { should_disable = false, reason = "disabled" }
  end
  if cfg.DisableVehicleCameraAutoRecenter == true then
    return { should_disable = true, reason = "disable_auto_recenter" }
  end
  return { should_disable = false, reason = "vanilla" }
end

-- ============================================================================
-- 21. QOL-14: NPC Investigation Notebook (auto-updated dialogue side card)
-- ============================================================================

function PatrolRules.create_npc_notebook_state()
  return {
    records = {},
    order = {},
    total_findings = 0,
  }
end

local function normalize_finding_text(text)
  if type(text) ~= "string" then
    return ""
  end
  local cleaned = text:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  return cleaned
end

function PatrolRules.purge_npc_notebook(state, now_sec, cfg)
  if not state or type(state.records) ~= "table" then
    return 0
  end
  local ttl = (cfg and is_finite_number(cfg.EntryTtlSec) and cfg.EntryTtlSec > 0) and cfg.EntryTtlSec or 900.0
  local max_npcs = (cfg and is_finite_number(cfg.MaxTrackedNpcs) and cfg.MaxTrackedNpcs >= 4) and math.floor(cfg.MaxTrackedNpcs) or 32
  local removed = 0
  local kept_order = {}

  for i = 1, #(state.order or {}) do
    local id = state.order[i]
    local rec = state.records[id]
    if rec and is_finite_number(now_sec) and (now_sec - (rec.updated_at or 0)) <= ttl then
      kept_order[#kept_order + 1] = id
    else
      if rec then
        state.records[id] = nil
        removed = removed + 1
      end
    end
  end

  while #kept_order > max_npcs do
    local oldest_id = table.remove(kept_order, 1)
    if oldest_id and state.records[oldest_id] then
      state.records[oldest_id] = nil
      removed = removed + 1
    end
  end

  state.order = kept_order
  return removed
end

function PatrolRules.record_npc_finding(state, npc_id, npc_label, finding_key, finding_text, now_sec, cfg)
  if not state or type(npc_id) ~= "string" or npc_id == "" then
    return false
  end
  if cfg and cfg.Enabled == false then
    return false
  end
  local text = normalize_finding_text(finding_text)
  if text == "" then
    return false
  end

  PatrolRules.purge_npc_notebook(state, now_sec, cfg)

  local rec = state.records[npc_id]
  if not rec then
    rec = {
      id = npc_id,
      label = (type(npc_label) == "string" and npc_label ~= "") and npc_label or nil,
      entries = {},
      seen_keys = {},
      seen_texts = {},
      updated_at = now_sec or 0,
    }
    state.records[npc_id] = rec
    state.order[#state.order + 1] = npc_id
  else
    if type(npc_label) == "string" and npc_label ~= "" then
      rec.label = npc_label
    end
    rec.updated_at = now_sec or rec.updated_at
  end

  local norm_key = (type(finding_key) == "string" and finding_key ~= "") and string.lower(finding_key) or nil
  local norm_text = string.lower(text)
  if (norm_key and rec.seen_keys[norm_key]) or rec.seen_texts[norm_text] then
    return false
  end

  local max_entries = (cfg and is_finite_number(cfg.MaxEntriesPerNpc) and cfg.MaxEntriesPerNpc >= 1) and math.floor(cfg.MaxEntriesPerNpc) or 8
  if #rec.entries >= max_entries then
    local dropped = table.remove(rec.entries, 1)
    if dropped then
      if dropped.key then
        rec.seen_keys[dropped.key] = nil
      end
      if dropped.norm_text then
        rec.seen_texts[dropped.norm_text] = nil
      end
    end
  end

  rec.entries[#rec.entries + 1] = {
    key = norm_key,
    text = text,
    norm_text = norm_text,
    at = now_sec or 0,
  }
  if norm_key then
    rec.seen_keys[norm_key] = true
  end
  rec.seen_texts[norm_text] = true
  state.total_findings = (state.total_findings or 0) + 1
  return true
end

function PatrolRules.format_npc_notebook(state, npc_id, fallback_label, now_sec, cfg)
  if not cfg or cfg.Enabled ~= true then
    return { should_show = false, heading = "", body = "", entry_count = 0, reason = "disabled" }
  end
  PatrolRules.purge_npc_notebook(state, now_sec, cfg)

  local rec = (type(npc_id) == "string" and npc_id ~= "") and state.records[npc_id] or nil
  local label = (rec and rec.label) or (type(fallback_label) == "string" and fallback_label ~= "" and fallback_label) or nil
  local heading = label and ("CARNET — " .. label) or "CARNET PNJ"

  if not rec or #(rec.entries or {}) == 0 then
    if cfg.ShowWhenEmpty == true then
      return {
        should_show = true,
        heading = heading,
        body = "Aucun indice relevé sur cette personne.",
        entry_count = 0,
        reason = "empty_placeholder",
      }
    end
    return { should_show = false, heading = heading, body = "", entry_count = 0, reason = "no_findings" }
  end

  local lines = {}
  for i = 1, #rec.entries do
    lines[#lines + 1] = "- " .. rec.entries[i].text
  end
  return {
    should_show = true,
    heading = heading,
    body = table.concat(lines, "\n"),
    entry_count = #rec.entries,
    reason = "has_findings",
  }
end

-- ============================================================================
-- 22. VEH-00: Stuck Vehicle Entry Guard (pure logic)
-- ============================================================================

function PatrolRules.create_vehicle_entry_guard_state()
  return {
    entering_started_at = nil,
    last_recovery_at = -1e9,
    recovery_count = 0,
  }
end

function PatrolRules.evaluate_vehicle_entry_stuck(state, ctx, now_sec)
  if not state or not ctx then
    return { should_recover = false, reason = "no_context" }
  end
  local is_stuck_flag = (ctx.is_entering_or_exiting == true) and (ctx.is_seated_in_vehicle ~= true)
  local manual = (ctx.manual_trigger == true)
  if manual then
    if (now_sec - (state.last_recovery_at or -1e9)) < 2.0 then
      return { should_recover = false, reason = "cooldown" }
    end
    return { should_recover = true, reason = "manual_vehicle_entry_unlock" }
  end
  if not is_stuck_flag then
    state.entering_started_at = nil
    return { should_recover = false, reason = "not_stuck" }
  end
  if state.entering_started_at == nil then
    state.entering_started_at = now_sec
    return { should_recover = false, reason = "timer_started" }
  end
  if (now_sec - state.entering_started_at) < 6.0 then
    return { should_recover = false, reason = "within_grace" }
  end
  if (now_sec - (state.last_recovery_at or -1e9)) < 5.0 then
    return { should_recover = false, reason = "cooldown" }
  end
  return { should_recover = true, reason = "vehicle_entry_stuck_timeout" }
end

-- ============================================================================
-- 23. QOL-15: Cancel Active Player Action on Native Escape (ClientSafe)
-- ============================================================================

function PatrolRules.create_action_cancel_state()
  return {
    active_ability_id = nil,
    active_kind = nil,
    started_at = nil,
    last_cancel_at = -1e9,
    cancel_count = 0,
  }
end

function PatrolRules.on_cancellable_action_started(state, ability_id, action_kind, now_sec)
  if not state or type(ability_id) ~= "string" or ability_id == "" then
    return
  end
  state.active_ability_id = ability_id
  state.active_kind = action_kind or "interaction"
  state.started_at = now_sec or 0
end

function PatrolRules.on_cancellable_action_ended(state, ability_id)
  if not state then
    return
  end
  if ability_id == nil or state.active_ability_id == ability_id then
    state.active_ability_id = nil
    state.active_kind = nil
    state.started_at = nil
  end
end

local function is_action_kind_allowed(kind, cfg)
  if kind == "documents" then
    return cfg.AllowCancelDocuments == true
  elseif kind == "dui_or_search" then
    return cfg.AllowCancelDuiAndSearch == true
  elseif kind == "interview_or_report" then
    return cfg.AllowCancelInterviewsAndReports == true
  elseif kind == "greet" then
    return cfg.AllowCancelGreet == true
  end
  return true
end

function PatrolRules.evaluate_action_cancel(state, ctx, now_sec, cfg)
  if not cfg or cfg.Enabled ~= true then
    return { should_cancel = false, reason = "disabled" }
  end
  if not state or not ctx then
    return { should_cancel = false, reason = "no_context" }
  end

  local manual = (ctx.manual_trigger == true)
  local from_escape = (ctx.from_escape == true)
  if from_escape and cfg.CancelOnEscape ~= true then
    return { should_cancel = false, reason = "escape_cancel_disabled" }
  end

  -- Never hijack Escape when a menu/map/report is already open.
  if from_escape and ctx.menu_already_open == true then
    return { should_cancel = false, reason = "menu_already_open" }
  end

  local cooldown = is_finite_number(cfg.CancelCooldownSec) and cfg.CancelCooldownSec or 0.5
  if (now_sec - (state.last_cancel_at or -1e9)) < cooldown then
    return { should_cancel = false, reason = "cooldown" }
  end

  local has_tracked = (type(state.active_ability_id) == "string" and state.active_ability_id ~= "")
  local docs_visible = (ctx.documents_visible == true)

  if not has_tracked and not docs_visible then
    return { should_cancel = false, reason = "no_active_cancellable_action" }
  end

  if has_tracked and is_finite_number(state.started_at) and is_finite_number(now_sec) then
    local age = now_sec - state.started_at
    -- Expire stale tracked ability after 90s so Escape is never hijacked by an orphaned reference.
    if age > 90.0 and not docs_visible then
      state.active_ability_id = nil
      state.active_kind = nil
      state.started_at = nil
      return { should_cancel = false, reason = "tracked_action_expired" }
    end
    if from_escape and age < 0.12 then
      return { should_cancel = false, reason = "too_early" }
    end
  end

  local kind = has_tracked and (state.active_kind or "interaction") or "documents"
  if not manual and not is_action_kind_allowed(kind, cfg) then
    return { should_cancel = false, reason = "category_disabled" }
  end

  return {
    should_cancel = true,
    suppress_pause_menu = from_escape,
    hide_documents = docs_visible or (kind == "documents"),
    stop_dialogue_and_montage = (cfg.StopDialogueAndMontage == true),
    action_kind = kind,
    reason = manual and "manual_action_cancel" or ("escape_cancel_" .. tostring(kind)),
  }
end

function PatrolRules.mark_action_cancelled(state, now_sec)
  if not state then
    return
  end
  state.active_ability_id = nil
  state.active_kind = nil
  state.started_at = nil
  state.last_cancel_at = now_sec or 0
  state.cancel_count = (state.cancel_count or 0) + 1
end

-- ============================================================================
-- 24. VEH-01 / VEH-02: Vehicle Spotlights, Matrix Sign & Flashlight QoL
-- ============================================================================

function PatrolRules.create_vehicle_lights_state()
  return {
    vehicles = {},
    restored_spotlights_count = 0,
    restored_matrix_count = 0,
    boosted_lights_count = 0,
  }
end

function PatrolRules.record_vehicle_lights_state(state, veh_id, spotlights_on, matrix_state)
  if not state or type(veh_id) ~= "string" or veh_id == "" then
    return
  end
  local entry = state.vehicles[veh_id]
  if not entry then
    entry = { spotlights_on = false, matrix_state = nil }
    state.vehicles[veh_id] = entry
  end
  if type(spotlights_on) == "boolean" then
    entry.spotlights_on = spotlights_on
  end
  if matrix_state ~= nil then
    local is_blank = (matrix_state == 0) or (type(matrix_state) == "string" and string.lower(matrix_state) == "blank")
    if is_blank then
      entry.matrix_state = nil
    else
      entry.matrix_state = matrix_state
    end
  end
end

function PatrolRules.evaluate_lights_on_driver_exit(state, veh_id, cfg)
  if not cfg or cfg.Enabled ~= true then
    return { restore_spotlights = false, restore_matrix = false, matrix_state = nil, reason = "disabled" }
  end
  local entry = state and veh_id and state.vehicles and state.vehicles[veh_id]
  if not entry then
    return { restore_spotlights = false, restore_matrix = false, matrix_state = nil, reason = "untracked_vehicle" }
  end
  local want_spot = (cfg.KeepSpotlightsOnExit == true) and (entry.spotlights_on == true)
  local want_matrix = (cfg.KeepMatrixSignOnExit == true) and (entry.matrix_state ~= nil)
  if not want_spot and not want_matrix then
    return { restore_spotlights = false, restore_matrix = false, matrix_state = nil, reason = "nothing_to_preserve" }
  end
  return {
    restore_spotlights = want_spot,
    restore_matrix = want_matrix,
    matrix_state = want_matrix and entry.matrix_state or nil,
    reason = "preserve_lights_on_exit",
  }
end

function PatrolRules.compute_light_boost(base_val, multiplier, max_cap)
  if not is_finite_number(base_val) or base_val <= 0 then
    return nil
  end
  if not is_finite_number(multiplier) or multiplier <= 1.0 then
    return base_val
  end
  local boosted = base_val * multiplier
  if is_finite_number(max_cap) and boosted > max_cap then
    boosted = max_cap
  end
  return boosted
end

-- ============================================================================
-- 25. INV-01: Trunk Big-Tool Disappearing (0) Recovery (HostAuthoritative)
-- ============================================================================

function PatrolRules.create_trunk_fix_state()
  return {
    last_recover_at = -1e9,
    recover_count = 0,
  }
end

function PatrolRules.evaluate_trunk_equipment_recovery(state, ctx, now_sec, cfg)
  if not cfg or cfg.Enabled ~= true or cfg.PreventEmptyBigToolBug ~= true then
    return { should_recover = false, reason = "disabled" }
  end
  if not state or not ctx then
    return { should_recover = false, reason = "no_context" }
  end
  if ctx.is_host ~= true then
    return { should_recover = false, reason = "requires_host_authority" }
  end
  if ctx.carrying_tool ~= true then
    return { should_recover = false, reason = "not_carrying_big_tool" }
  end
  local current = is_finite_number(ctx.current_count) and ctx.current_count or nil
  local max_count = is_finite_number(ctx.max_count) and ctx.max_count or nil
  if current == nil or max_count == nil or max_count <= 0 then
    return { should_recover = false, reason = "invalid_counts" }
  end
  if current > 0 then
    return { should_recover = false, reason = "tool_count_healthy" }
  end
  local cooldown = is_finite_number(cfg.RecoverCooldownSec) and cfg.RecoverCooldownSec or 2.0
  if (now_sec - (state.last_recover_at or -1e9)) < cooldown then
    return { should_recover = false, reason = "cooldown" }
  end
  return {
    should_recover = true,
    target_count = math.floor(max_count),
    tool_name = tostring(ctx.tool_name or "BigTool"),
    reason = "empty_big_tool_count_recovered",
  }
end

function PatrolRules.mark_trunk_equipment_recovered(state, now_sec)
  if not state then
    return
  end
  state.last_recover_at = is_finite_number(now_sec) and now_sec or 0
  state.recover_count = (state.recover_count or 0) + 1
end

-- ============================================================================
-- 26. ACC-07 / WNT-02: Preserve Wanted / Stolen Status Across Accidents
-- ============================================================================

function PatrolRules.create_accident_wanted_state()
  return {
    snapshots = {},
    order = {},
    restored_count = 0,
  }
end

function PatrolRules.record_vehicle_wanted_snapshot(state, veh_id, ctx, now_sec)
  if not state or type(veh_id) ~= "string" or veh_id == "" or not ctx then
    return false
  end
  local was_stolen = (ctx.is_reported_stolen == true)
  local was_wanted_registry = (ctx.in_wanted_registry == true)
  local driver_warrant = (ctx.driver_has_open_warrant == true)
  if not was_stolen and not was_wanted_registry and not driver_warrant then
    return false
  end
  local prev = state.snapshots[veh_id]
  if not prev then
    state.order[#state.order + 1] = veh_id
    while #state.order > 64 do
      local oldest = table.remove(state.order, 1)
      state.snapshots[oldest] = nil
    end
  end
  state.snapshots[veh_id] = {
    was_stolen = was_stolen or (prev and prev.was_stolen == true) or false,
    was_wanted_registry = was_wanted_registry or (prev and prev.was_wanted_registry == true) or false,
    driver_warrant = driver_warrant or (prev and prev.driver_warrant == true) or false,
    at = is_finite_number(now_sec) and now_sec or 0,
  }
  return true
end

function PatrolRules.evaluate_wanted_status_after_accident(state, veh_id, ctx, now_sec, cfg)
  if not cfg or cfg.Enabled ~= true or cfg.PreserveWantedStatusAcrossAccidents ~= true then
    return { should_restore = false, restore_stolen = false, restore_warrant = false, reason = "disabled" }
  end
  if not state or type(veh_id) ~= "string" or veh_id == "" or not ctx then
    return { should_restore = false, restore_stolen = false, restore_warrant = false, reason = "no_context" }
  end
  if ctx.is_host ~= true then
    return { should_restore = false, restore_stolen = false, restore_warrant = false, reason = "requires_host_authority" }
  end
  local snap = state.snapshots[veh_id]
  if not snap or not is_finite_number(snap.at) or (now_sec - snap.at) > 600.0 then
    return { should_restore = false, restore_stolen = false, restore_warrant = false, reason = "no_prior_wanted_snapshot" }
  end
  local restore_stolen = (snap.was_stolen == true or snap.was_wanted_registry == true) and (ctx.current_is_reported_stolen ~= true)
  local restore_warrant = (snap.driver_warrant == true) and (ctx.current_driver_has_warrant ~= true)
  if not restore_stolen and not restore_warrant then
    return { should_restore = false, restore_stolen = false, restore_warrant = false, reason = "status_already_preserved" }
  end
  state.restored_count = (state.restored_count or 0) + 1
  return {
    should_restore = true,
    restore_stolen = restore_stolen,
    restore_warrant = restore_warrant,
    reason = "accident_cleared_original_wanted_status",
  }
end

-- ============================================================================
-- 27. CELL-01: Make All Precinct Holding Cells Usable (HostAuthoritative)
-- ============================================================================

function PatrolRules.create_holding_cell_state()
  return {
    player_occupied_cells = {},
    unlocked_count = 0,
  }
end

function PatrolRules.mark_cell_player_occupied(state, cell_id, now_sec)
  if not state or type(cell_id) ~= "string" or cell_id == "" then
    return
  end
  state.player_occupied_cells[cell_id] = is_finite_number(now_sec) and now_sec or 0
end

function PatrolRules.evaluate_holding_cell_unlock(state, cell_id, ctx, cfg)
  if not cfg or cfg.Enabled ~= true or cfg.MakeAllHoldingCellsUsable ~= true then
    return { should_unlock = false, should_clear_ambient = false, reason = "disabled" }
  end
  if not state or type(cell_id) ~= "string" or cell_id == "" or not ctx then
    return { should_unlock = false, should_clear_ambient = false, reason = "no_context" }
  end
  if state.player_occupied_cells[cell_id] ~= nil then
    return { should_unlock = false, should_clear_ambient = false, reason = "occupied_by_player_arrestee" }
  end
  local needs_clear = (ctx.is_empty == false) and (ctx.is_host == true)
  local needs_interact = (ctx.can_interact ~= true) or (ctx.starts_out_empty ~= true)
  if not needs_clear and not needs_interact then
    return { should_unlock = false, should_clear_ambient = false, reason = "cell_already_usable" }
  end
  state.unlocked_count = (state.unlocked_count or 0) + 1
  return {
    should_unlock = true,
    should_clear_ambient = needs_clear,
    reason = needs_clear and "clear_ambient_prisoner_and_enable_cell" or "enable_holding_cell_interaction",
  }
end

return PatrolRules
