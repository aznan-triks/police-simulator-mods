-- QOL-05 + PHY-01/PHY-02: Safe Grounded Position History, Fall-Through-Map Guard, and Manual Unstuck.
-- Network scope: ClientSafe.
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local Unstuck = {}

local mod_cfg = nil
local unstuck_state = PatrolRules.create_unstuck_state()

local function read_character_location(ch)
  local ok, loc = UEBridge.SafeInvoke(ch, "K2_GetActorLocation")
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

local function is_character_grounded(ch)
  local move_comp = UEBridge.SafeGetProperty(ch, "CharacterMovement")
  if not UEBridge.IsValidObject(move_comp) then
    move_comp = UEBridge.SafeGetProperty(ch, "CharacterMovementComponent")
  end
  if UEBridge.IsValidObject(move_comp) then
    local ok_fall, is_falling = UEBridge.SafeInvoke(move_comp, "IsFalling")
    if ok_fall and type(is_falling) == "boolean" then
      return not is_falling
    end
  end
  -- Fail-closed: never record a position as safe when grounded state cannot be confirmed.
  return false
end

local function teleport_character(ch, target, reason)
  if not UEBridge.IsValidObject(ch) or not target then
    return false
  end
  local ok_veh, veh = UEBridge.SafeInvoke(ch, "GetDrivingVehicle")
  if ok_veh and UEBridge.IsValidObject(veh) then
    ModLog.Once("unstuck_in_veh", "INFO", "Unstuck skipped pawn teleport while seated inside a vehicle; exit vehicle first.")
    return false
  end
  local vec = { X = target.x, Y = target.y, Z = target.z }
  local ok_set, moved = UEBridge.SafeInvoke(ch, "K2_SetActorLocation", vec, false, {}, true)
  local ok = ok_set and moved == true
  if not ok then
    local ok_tp, tp_moved = UEBridge.SafeInvoke(ch, "K2_TeleportTo", vec, { Pitch = 0.0, Yaw = 0.0, Roll = 0.0 })
    ok = ok_tp and tp_moved == true
  end
  if ok then
    PatrolRules.mark_teleported(unstuck_state, UEBridge.now_sec())
    ModLog.Info(string.format(
      "Unstuck teleported player to (%.0f, %.0f, %.0f) [reason=%s, count=%d].",
      target.x,
      target.y,
      target.z,
      tostring(reason),
      unstuck_state.teleport_count
    ))
  else
    ModLog.Once("unstuck_tp_fail", "WARN", "Unstuck could not move player via K2_SetActorLocation/K2_TeleportTo (returned false).")
  end
  return ok
end

local function sample_step()
  if not mod_cfg or not mod_cfg.Unstuck.Enabled then
    return
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end
  local ch = UEBridge.GetLocalPlayerCharacter()
  if not UEBridge.IsValidObject(ch) then
    return
  end
  local pos = read_character_location(ch)
  if not pos then
    return
  end

  local now = UEBridge.now_sec()
  local fall_decision = PatrolRules.evaluate_fall_guard(unstuck_state, pos, now, mod_cfg.Unstuck)
  if fall_decision.should_teleport then
    teleport_character(ch, fall_decision.target, fall_decision.reason)
    return
  end

  local grounded = is_character_grounded(ch)
  PatrolRules.record_safe_position(unstuck_state, pos, { is_grounded = grounded }, now, mod_cfg.Unstuck)
end

function Unstuck.trigger_manual_unstuck()
  if not mod_cfg or not mod_cfg.Unstuck.Enabled then
    return
  end
  local allowed, role, deny_reason = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    ModLog.Info("Manual Unstuck disabled in current session (" .. tostring(deny_reason) .. ", role=" .. role .. ").")
    return
  end
  local ch = UEBridge.GetLocalPlayerCharacter()
  if not UEBridge.IsValidObject(ch) then
    ModLog.Warn("Manual Unstuck skipped: no valid local player character.")
    return
  end
  local decision = PatrolRules.plan_manual_unstuck(unstuck_state, UEBridge.now_sec(), mod_cfg.Unstuck)
  if decision.should_teleport then
    teleport_character(ch, decision.target, decision.reason)
  else
    ModLog.Info("Manual Unstuck unavailable: " .. tostring(decision.reason))
  end
end

function Unstuck.init(cfg)
  mod_cfg = cfg
  unstuck_state = PatrolRules.create_unstuck_state()

  local sec = cfg.Unstuck
  if not sec.Enabled then
    ModLog.Debug("Unstuck disabled in config.ini.")
    return
  end

  UEBridge.RegisterNativeUnstuckHandler("Unstuck.Teleport", Unstuck.trigger_manual_unstuck)

  local interval_ms = math.max(100, math.floor(sec.SampleIntervalSec * 1000))
  UEBridge.StartLoop("Unstuck.Sampler", interval_ms, sample_step)
end

return Unstuck
