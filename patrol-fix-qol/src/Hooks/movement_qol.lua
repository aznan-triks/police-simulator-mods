-- QOL-04 & VEH-00: Movement QoL (Sprint while Escorting, Sprint/Escort Multipliers, Safe Vehicle Entry Guard, Hybrid).
-- Unlocks GA_Sprint_C during NPC escort by removing Player.State.Escorting from ActivationBlockedTags
-- on BOTH Default__GA_Sprint_C and every live GA_Sprint_C instance using BlueprintGameplayTagLibrary:RemoveGameplayTag.
-- Protects vehicle entry against stuck IsEnteringOrExitingVehicle / DrivingLock / ObjectLock states.
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local MovementQoL = {}

local mod_cfg = nil
local sprint_seq = 0
local escort_seq = 0
local sprint_active = false
local escort_active = false
local saved_sprint_base_speed = nil
local applied_sprint_speed = nil
local saved_escort_base_speed = nil
local applied_escort_speed = nil
local saved_npc_base_speed = nil
local applied_npc_speed = nil
local active_escorted_npc = nil
local saved_npc_sprint_base_speed = nil
local applied_npc_sprint_speed = nil
local patched_sprint_abilities = {}
local cached_enter_vehicle_ab = nil
local vehicle_entry_state = PatrolRules.create_vehicle_entry_guard_state()
local vanilla_enter_rate = nil
local vanilla_exit_rate = nil

local MAX_SAFE_VEHICLE_ANIM_RATE = 2.0
local SPRINT_ABILITY_CLASS = "/Game/Core/Game/Abilities/Base/GA_Sprint.GA_Sprint_C"

local CLIENT_RESTART_HOOKS = {
  "/Script/Engine.PlayerController:ClientRestart",
}

local SPRINT_ACTIVATE_HOOKS = {
  "/Game/Core/Game/Abilities/Base/GA_Sprint.GA_Sprint_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Base/GA_Sprint.GA_Sprint_C:K2_ActivateAbility",
}

local ESCORT_MOVE_MODE_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/Escorting/GA_EscortNpc.GA_EscortNpc_C:EnableEscortMovementMode",
  "Function /Game/Core/Game/Abilities/Actions/Escorting/GA_EscortNpc.GA_EscortNpc_C:EnableEscortMovementMode",
}

local VEHICLE_ENTER_HOOKS = {
  "/Game/Core/Game/Abilities/Base/GA_InteractEnterPlayerVehicle.GA_InteractEnterPlayerVehicle_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Base/GA_InteractEnterPlayerVehicle.GA_InteractEnterPlayerVehicle_C:K2_ActivateAbility",
}

local VEHICLE_ENTER_END_HOOKS = {
  "/Game/Core/Game/Abilities/Base/GA_InteractEnterPlayerVehicle.GA_InteractEnterPlayerVehicle_C:K2_OnEndAbility",
  "Function /Game/Core/Game/Abilities/Base/GA_InteractEnterPlayerVehicle.GA_InteractEnterPlayerVehicle_C:K2_OnEndAbility",
}

local VEHICLE_DRIVER_EXIT_HOOKS = {
  "/Game/Core/Game/Abilities/Base/Vehicle/GA_InteractPlayerVehicle_DriverExit.GA_InteractPlayerVehicle_DriverExit_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Base/Vehicle/GA_InteractPlayerVehicle_DriverExit.GA_InteractPlayerVehicle_DriverExit_C:K2_ActivateAbility",
}

local VEHICLE_CODRIVER_EXIT_HOOKS = {
  "/Game/Core/Game/Abilities/Base/GA_InteractPlayerVehicle_CodriverExit.GA_InteractPlayerVehicle_CodriverExit_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Base/GA_InteractPlayerVehicle_CodriverExit.GA_InteractPlayerVehicle_CodriverExit_C:K2_ActivateAbility",
}

local SPRINT_START_HOOKS = {
  "/Game/Core/Game/Abilities/Base/GA_Sprint.GA_Sprint_C:StartSprint",
  "Function /Game/Core/Game/Abilities/Base/GA_Sprint.GA_Sprint_C:StartSprint",
}

local SPRINT_END_HOOKS = {
  "/Game/Core/Game/Abilities/Base/GA_Sprint.GA_Sprint_C:EndSprint",
  "Function /Game/Core/Game/Abilities/Base/GA_Sprint.GA_Sprint_C:EndSprint",
}

local SPRINT_END_ABILITY_HOOKS = {
  "/Game/Core/Game/Abilities/Base/GA_Sprint.GA_Sprint_C:K2_OnEndAbility",
  "Function /Game/Core/Game/Abilities/Base/GA_Sprint.GA_Sprint_C:K2_OnEndAbility",
}

local ESCORT_ACTIVATE_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/Escorting/GA_EscortNpc.GA_EscortNpc_C:K2_ActivateAbilityFromEvent",
  "Function /Game/Core/Game/Abilities/Actions/Escorting/GA_EscortNpc.GA_EscortNpc_C:K2_ActivateAbilityFromEvent",
}

local ESCORT_START_ABILITY_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/Escorting/GA_StartEscortNpc.GA_StartEscortNpc_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/Escorting/GA_StartEscortNpc.GA_StartEscortNpc_C:K2_ActivateAbility",
}

local ESCORT_END_ABILITY_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/Escorting/GA_EscortNpc.GA_EscortNpc_C:K2_OnEndAbility",
  "Function /Game/Core/Game/Abilities/Actions/Escorting/GA_EscortNpc.GA_EscortNpc_C:K2_OnEndAbility",
}

local ESCORT_STOP_ABILITY_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/Escorting/GA_StopEscortingNpc.GA_StopEscortingNpc_C:K2_ActivateAbility",
  "Function /Game/Core/Game/Abilities/Actions/Escorting/GA_StopEscortingNpc.GA_StopEscortingNpc_C:K2_ActivateAbility",
}

local function get_move_comp(actor)
  if not UEBridge.IsValidObject(actor) then
    return nil
  end
  local comp = UEBridge.SafeGetProperty(actor, "CharacterMovement")
  if UEBridge.IsValidObject(comp) then
    return comp
  end
  comp = UEBridge.SafeGetProperty(actor, "CharMoveComp")
  if UEBridge.IsValidObject(comp) then
    return comp
  end
  return nil
end

local function warn_if_coop_guest_multiplier(role, multiplier)
  if role == "Guest" and not (mod_cfg and mod_cfg.Multiplayer and mod_cfg.Multiplayer.BothPlayersHaveMod) and type(multiplier) == "number" and math.abs(multiplier - 1.0) >= 1e-4 then
    ModLog.Once(
      "mov_guest_mult_warn",
      "WARN",
      "MovementQoL speed multiplier != 1.0 on Coop Guest without BothPlayersHaveMod may cause server movement corrections."
    )
  end
end

local function is_character_still_sprinting(ch)
  local ok_spr, is_spr = UEBridge.SafeInvoke(ch, "IsSprinting")
  if ok_spr and type(is_spr) == "boolean" then
    return is_spr
  end
  return true
end

local function is_character_still_escorting(ch)
  local ok_esc, is_esc = UEBridge.SafeInvoke(ch, "IsEscorting")
  if ok_esc and type(is_esc) == "boolean" then
    return is_esc
  end
  local prop_esc, ok_p = UEBridge.SafeGetProperty(ch, "bIsEscorting")
  if ok_p and type(prop_esc) == "boolean" then
    return prop_esc
  end
  return true
end

local function restore_speed_if_mod_applied(move_comp, saved_base, applied_speed)
  if not UEBridge.IsValidObject(move_comp) or type(saved_base) ~= "number" or type(applied_speed) ~= "number" then
    return false
  end
  local current_speed, ok = UEBridge.SafeGetProperty(move_comp, "MaxWalkSpeed")
  if not ok or type(current_speed) ~= "number" then
    return false
  end
  if math.abs(current_speed - applied_speed) < 1.0 then
    UEBridge.SafeSetProperty(move_comp, "MaxWalkSpeed", saved_base)
    return true
  end
  return false
end

local function get_gameplay_tag_library()
  local ok, lib = pcall(StaticFindObject, "/Script/GameplayTags.Default__BlueprintGameplayTagLibrary")
  if ok and UEBridge.IsValidObject(lib) then
    return lib
  end
  return nil
end

-- Removes Player.State.Escorting cleanly via native C++ BlueprintGameplayTagLibrary:RemoveGameplayTag
-- (which rebuilds ParentTags properly in UE4), with a ForEach fallback for safety.
local function strip_escorting_tag_from_container(tag_container)
  if tag_container == nil then
    return false
  end
  local removed = false

  -- Primary: native C++ RemoveGameplayTag(InOutTagContainer, Tag)
  local tag_lib = get_gameplay_tag_library()
  local escort_fname = UEBridge.MakeFName("Player.State.Escorting")
  if UEBridge.IsValidObject(tag_lib) and escort_fname ~= nil then
    local ok_rem, res_rem = UEBridge.SafeInvoke(tag_lib, "RemoveGameplayTag", tag_container, { TagName = escort_fname })
    if ok_rem and res_rem == true then
      removed = true
    end
  end

  -- Secondary fallback: wipe matching FName entries directly in GameplayTags and ParentTags
  local none_fname = UEBridge.MakeFName("None")
  if none_fname ~= nil then
    for _, arr_prop in ipairs({ "GameplayTags", "ParentTags" }) do
      pcall(function()
        local arr = tag_container[arr_prop]
        if arr == nil then
          return
        end
        if arr.ForEach ~= nil then
          arr:ForEach(function(_idx, elem_ref)
            local tag = elem_ref
            if type(elem_ref) == "userdata" and elem_ref.get ~= nil then
              local ok_g, unwrapped = pcall(function() return elem_ref:get() end)
              if ok_g and unwrapped ~= nil then
                tag = unwrapped
              end
            end
            if tag ~= nil and UEBridge.ToNameString(tag.TagName) == "Player.State.Escorting" then
              tag.TagName = none_fname
              removed = true
            end
          end)
        else
          local n = (arr.GetArrayNum ~= nil) and arr:GetArrayNum() or #arr
          if type(n) == "number" and n > 0 then
            for i = 1, n do
              local tag = arr[i]
              if tag ~= nil and UEBridge.ToNameString(tag.TagName) == "Player.State.Escorting" then
                tag.TagName = none_fname
                removed = true
              end
            end
          end
        end
      end)
    end
  end

  return removed
end

local function patch_single_sprint_ability(ab)
  if not UEBridge.IsValidObject(ab) then
    return false
  end
  local full_name = UEBridge.GetFullNameSafe(ab)
  if full_name ~= "" and patched_sprint_abilities[full_name] then
    return false
  end
  local blocked, ok_b = UEBridge.SafeGetProperty(ab, "ActivationBlockedTags")
  if not ok_b or blocked == nil then
    return false
  end
  local removed = strip_escorting_tag_from_container(blocked)
  if removed then
    if full_name ~= "" then
      patched_sprint_abilities[full_name] = true
    end
    ModLog.Info("MovementQoL unlocked GA_Sprint_C while escorting on " .. tostring(full_name) .. ".")
  end
  return removed
end

local function unlock_sprint_while_escorting(explicit_sprint_ab)
  if not mod_cfg or not mod_cfg.MovementQoL.Enabled then
    return false
  end
  local unlock = PatrolRules.evaluate_escort_sprint_unlock(mod_cfg.MovementQoL)
  if not unlock.should_allow then
    return false
  end

  local targets = {}
  if UEBridge.IsValidObject(explicit_sprint_ab) then
    targets[#targets + 1] = explicit_sprint_ab
  end
  local ok_cdo, cdo = pcall(StaticFindObject, "/Game/Core/Game/Abilities/Base/GA_Sprint.Default__GA_Sprint_C")
  if ok_cdo and UEBridge.IsValidObject(cdo) then
    targets[#targets + 1] = cdo
  end
  local live_ab = UEBridge.FindFirstCached("GA_Sprint_C")
  if UEBridge.IsValidObject(live_ab) then
    targets[#targets + 1] = live_ab
  end

  local any_removed = false
  for i = 1, #targets do
    if patch_single_sprint_ability(targets[i]) then
      any_removed = true
    end
  end
  return any_removed
end

local function capture_escorted_npc(ability_obj)
  if not UEBridge.IsValidObject(ability_obj) then
    return active_escorted_npc
  end
  local npc = UEBridge.SafeGetProperty(ability_obj, "EscortedNpc")
  if not UEBridge.IsValidObject(npc) then
    local ok_inpc, inpc = UEBridge.SafeInvoke(ability_obj, "GetInteractibleNpc")
    if ok_inpc and UEBridge.IsValidObject(inpc) then
      npc = inpc
    end
  end
  if UEBridge.IsValidObject(npc) then
    active_escorted_npc = npc
  end
  return active_escorted_npc
end

local function apply_escorted_npc_sprint_speed(player_sprint_speed)
  if not escort_active or not UEBridge.IsValidObject(active_escorted_npc) then
    return
  end
  if not UEBridge.HasServerAuthority() then
    return
  end
  local unlock = PatrolRules.evaluate_escort_sprint_unlock(mod_cfg.MovementQoL)
  if not unlock.should_allow then
    return
  end
  local npc_mc = get_move_comp(active_escorted_npc)
  if not UEBridge.IsValidObject(npc_mc) then
    return
  end
  local npc_cur, ok_n = UEBridge.SafeGetProperty(npc_mc, "MaxWalkSpeed")
  if not ok_n or type(npc_cur) ~= "number" or npc_cur <= 0 then
    return
  end
  local base_npc = saved_npc_sprint_base_speed or npc_cur
  local target_npc = math.max(player_sprint_speed * unlock.npc_sprint_lead_factor, unlock.min_sprint_speed_cms)
  if target_npc > npc_cur + 5.0 then
    saved_npc_sprint_base_speed = base_npc
    applied_npc_sprint_speed = target_npc
    UEBridge.SafeSetProperty(npc_mc, "MaxWalkSpeed", target_npc)
    ModLog.Debug(string.format("MovementQoL synced escorted NPC sprint speed: %.1f -> %.1f.", base_npc, target_npc))
  end
end

local function restore_escorted_npc_sprint_speed()
  if saved_npc_sprint_base_speed ~= nil and applied_npc_sprint_speed ~= nil and UEBridge.IsValidObject(active_escorted_npc) then
    local npc_mc = get_move_comp(active_escorted_npc)
    restore_speed_if_mod_applied(npc_mc, saved_npc_sprint_base_speed, applied_npc_sprint_speed)
  end
  saved_npc_sprint_base_speed = nil
  applied_npc_sprint_speed = nil
end

local function apply_active_escort_sprint_boost(ch, move_comp)
  local unlock = PatrolRules.evaluate_escort_sprint_unlock(mod_cfg.MovementQoL)
  if not escort_active or not sprint_active or not unlock.should_allow then
    return
  end
  if not UEBridge.IsValidObject(move_comp) then
    return
  end
  local current_speed, ok = UEBridge.SafeGetProperty(move_comp, "MaxWalkSpeed")
  if not ok or type(current_speed) ~= "number" or current_speed <= 0 then
    return
  end
  local mult = mod_cfg.MovementQoL.SprintSpeedMultiplier or 1.0
  local target = PatrolRules.compute_scaled_speed(unlock.min_sprint_speed_cms, mult) or unlock.min_sprint_speed_cms
  if current_speed < (target - 25.0) then
    saved_sprint_base_speed = saved_sprint_base_speed or current_speed
    applied_sprint_speed = target
    UEBridge.SafeSetProperty(move_comp, "MaxWalkSpeed", target)
    ModLog.Once("qol04_escort_sprint_active", "INFO", string.format("MovementQoL escort-sprint active: %.1f -> %.1f cm/s.", current_speed, target))
  end
  apply_escorted_npc_sprint_speed(target)
end

local function on_sprint_started_delayed(expected_seq)
  if expected_seq ~= sprint_seq or not sprint_active then
    return
  end
  if not mod_cfg or not mod_cfg.MovementQoL.Enabled then
    return
  end
  local allowed, role = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end
  warn_if_coop_guest_multiplier(role, mod_cfg.MovementQoL.SprintSpeedMultiplier)

  local ch = UEBridge.GetLocalPlayerCharacter()
  if not UEBridge.IsValidObject(ch) or not is_character_still_sprinting(ch) then
    return
  end
  local move_comp = get_move_comp(ch)
  if not UEBridge.IsValidObject(move_comp) then
    return
  end

  local current_speed, ok = UEBridge.SafeGetProperty(move_comp, "MaxWalkSpeed")
  if not ok or type(current_speed) ~= "number" or current_speed <= 0 then
    return
  end
  local base_speed = saved_sprint_base_speed or current_speed
  local unlock = PatrolRules.evaluate_escort_sprint_unlock(mod_cfg.MovementQoL)
  local effective_speed = current_speed

  if escort_active and unlock.should_allow and current_speed < (unlock.min_sprint_speed_cms - 25.0) then
    apply_active_escort_sprint_boost(ch, move_comp)
    return
  end

  local decision = PatrolRules.evaluate_movement_speed({
    is_sprinting = true,
    is_escorting = false,
    is_host = (UEBridge.CanRunModule("HostAuthoritative", mod_cfg) == true),
    base_speed = base_speed,
  }, mod_cfg.MovementQoL)

  if decision.should_apply and type(decision.target_speed) == "number" then
    saved_sprint_base_speed = base_speed
    applied_sprint_speed = decision.target_speed
    UEBridge.SafeSetProperty(move_comp, "MaxWalkSpeed", decision.target_speed)
    effective_speed = decision.target_speed
    ModLog.Debug(string.format("MovementQoL sprint speed: %.1f -> %.1f (x%.2f).", base_speed, decision.target_speed, decision.multiplier))
  end

  if escort_active and unlock.should_allow then
    apply_escorted_npc_sprint_speed(effective_speed)
  end
end

local function on_sprint_ended()
  sprint_seq = sprint_seq + 1
  sprint_active = false
  if mod_cfg and mod_cfg.MovementQoL.Enabled and mod_cfg.MovementQoL.RestoreVanillaOnEnd then
    if saved_sprint_base_speed ~= nil and applied_sprint_speed ~= nil then
      local ch = UEBridge.GetLocalPlayerCharacter()
      local move_comp = get_move_comp(ch)
      restore_speed_if_mod_applied(move_comp, saved_sprint_base_speed, applied_sprint_speed)
    end
  end
  restore_escorted_npc_sprint_speed()
  saved_sprint_base_speed = nil
  applied_sprint_speed = nil
end

local function on_escort_started_delayed(expected_seq, ability_obj)
  if expected_seq ~= escort_seq or not escort_active then
    return
  end
  if not mod_cfg or not mod_cfg.MovementQoL.Enabled then
    return
  end
  local allowed, role = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end
  warn_if_coop_guest_multiplier(role, mod_cfg.MovementQoL.EscortSpeedMultiplier)

  local ch = UEBridge.GetLocalPlayerCharacter()
  if not UEBridge.IsValidObject(ch) or not is_character_still_escorting(ch) then
    return
  end
  capture_escorted_npc(ability_obj)
  unlock_sprint_while_escorting(nil)
  local move_comp = get_move_comp(ch)
  if not UEBridge.IsValidObject(move_comp) then
    return
  end

  local current_speed, ok = UEBridge.SafeGetProperty(move_comp, "MaxWalkSpeed")
  if not ok or type(current_speed) ~= "number" or current_speed <= 0 then
    return
  end
  local is_host = UEBridge.CanRunModule("HostAuthoritative", mod_cfg) and UEBridge.HasServerAuthority()
  local base_speed = saved_escort_base_speed or current_speed
  local decision = PatrolRules.evaluate_movement_speed({
    is_sprinting = false,
    is_escorting = true,
    is_host = is_host,
    base_speed = base_speed,
  }, mod_cfg.MovementQoL)

  if decision.should_apply and type(decision.target_speed) == "number" then
    saved_escort_base_speed = base_speed
    applied_escort_speed = decision.target_speed
    UEBridge.SafeSetProperty(move_comp, "MaxWalkSpeed", decision.target_speed)

    if decision.apply_to_npc and is_host and UEBridge.IsValidObject(ability_obj) then
      local npc = UEBridge.SafeGetProperty(ability_obj, "EscortedNpc")
      if UEBridge.IsValidObject(npc) then
        local npc_mc = get_move_comp(npc)
        if UEBridge.IsValidObject(npc_mc) then
          local npc_speed, ok_n = UEBridge.SafeGetProperty(npc_mc, "MaxWalkSpeed")
          if ok_n and type(npc_speed) == "number" and npc_speed > 0 then
            local scaled_npc = PatrolRules.compute_scaled_speed(npc_speed, decision.multiplier)
            if scaled_npc then
              saved_npc_base_speed = npc_speed
              applied_npc_speed = scaled_npc
              active_escorted_npc = npc
              UEBridge.SafeSetProperty(npc_mc, "MaxWalkSpeed", scaled_npc)
            end
          end
        end
      end
    end

    ModLog.Debug(string.format("MovementQoL escort speed: %.1f -> %.1f (x%.2f).", base_speed, decision.target_speed, decision.multiplier))
  end
end

local function on_escort_ended()
  escort_seq = escort_seq + 1
  escort_active = false
  restore_escorted_npc_sprint_speed()
  if mod_cfg and mod_cfg.MovementQoL.Enabled and mod_cfg.MovementQoL.RestoreVanillaOnEnd then
    if saved_escort_base_speed ~= nil and applied_escort_speed ~= nil then
      local ch = UEBridge.GetLocalPlayerCharacter()
      local move_comp = get_move_comp(ch)
      restore_speed_if_mod_applied(move_comp, saved_escort_base_speed, applied_escort_speed)
    end
    if saved_npc_base_speed ~= nil and applied_npc_speed ~= nil and UEBridge.IsValidObject(active_escorted_npc) then
      local npc_mc = get_move_comp(active_escorted_npc)
      restore_speed_if_mod_applied(npc_mc, saved_npc_base_speed, applied_npc_speed)
    end
  end
  saved_escort_base_speed = nil
  applied_escort_speed = nil
  saved_npc_base_speed = nil
  applied_npc_speed = nil
  active_escorted_npc = nil
end

local function schedule_sprint_start()
  sprint_seq = sprint_seq + 1
  sprint_active = true
  local seq = sprint_seq
  UEBridge.SafeExecuteWithDelay(math.floor(50), function()
    on_sprint_started_delayed(seq)
  end)
end

local function schedule_escort_start(self_ctx)
  escort_seq = escort_seq + 1
  escort_active = true
  local seq = escort_seq
  local ab = self_ctx and self_ctx:get() or nil
  UEBridge.SafeExecuteWithDelay(math.floor(50), function()
    on_escort_started_delayed(seq, ab)
  end)
end

local function apply_vehicle_enter_exit_speed()
  if not mod_cfg or not mod_cfg.MovementQoL.Enabled then
    return
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end
  local da = UEBridge.FindFirstCached("FastEnterExitVehicleBalancingData")
  if not UEBridge.IsValidObject(da) then
    return
  end

  local enter_rate, ok_en = UEBridge.SafeGetProperty(da, "FastEnterVehiclePlayRate")
  if ok_en and type(enter_rate) == "number" and enter_rate > 0 then
    vanilla_enter_rate = vanilla_enter_rate or enter_rate
    local dec_en = PatrolRules.evaluate_vehicle_enter_exit_speed(vanilla_enter_rate, mod_cfg.MovementQoL)
    if dec_en.should_apply then
      local safe_en = math.min(dec_en.target_rate, MAX_SAFE_VEHICLE_ANIM_RATE)
      UEBridge.SafeSetProperty(da, "FastEnterVehiclePlayRate", safe_en)
    end
  end

  local exit_rate, ok_ex = UEBridge.SafeGetProperty(da, "FastExitVehiclePlayRate")
  if ok_ex and type(exit_rate) == "number" and exit_rate > 0 then
    vanilla_exit_rate = vanilla_exit_rate or exit_rate
    local dec_ex = PatrolRules.evaluate_vehicle_enter_exit_speed(vanilla_exit_rate, mod_cfg.MovementQoL)
    if dec_ex.should_apply then
      local safe_ex = math.min(dec_ex.target_rate, MAX_SAFE_VEHICLE_ANIM_RATE)
      if UEBridge.SafeSetProperty(da, "FastExitVehiclePlayRate", safe_ex) then
        ModLog.Once(
          "qol04_fast_veh_exit",
          "INFO",
          string.format("MovementQoL scaled vehicle enter/exit animation rate (exit %.2f -> %.2f, capped <= %.1f).", vanilla_exit_rate, safe_ex, MAX_SAFE_VEHICLE_ANIM_RATE)
        )
      end
    end
  end
end

-- VEH-00: Recover stuck vehicle-entry state (IsEnteringOrExitingVehicle / DrivingLock / ObjectLock).
local function recover_stuck_vehicle_entry(reason)
  local ch = UEBridge.GetLocalPlayerCharacter()
  if not UEBridge.IsValidObject(ch) then
    return false
  end
  local actions = {}
  if UEBridge.IsValidObject(cached_enter_vehicle_ab) then
    if UEBridge.SafeInvoke(cached_enter_vehicle_ab, "K2_CancelAbility") then
      actions[#actions + 1] = "CancelEnterVehicleAbility"
    else
      UEBridge.SafeInvoke(cached_enter_vehicle_ab, "K2_EndAbility")
    end
    cached_enter_vehicle_ab = nil
  end
  if UEBridge.HasServerAuthority() then
    if UEBridge.SafeInvoke(ch, "Multicast_CancelEnterVehicleProcedure") then
      actions[#actions + 1] = "CancelEnterVehicleProcedure"
    end
  end
  local dl, ok_dl = UEBridge.SafeGetProperty(ch, "DrivingLock")
  if ok_dl and type(dl) == "boolean" and dl == true then
    UEBridge.SafeSetProperty(ch, "DrivingLock", false)
    actions[#actions + 1] = "ClearDrivingLock"
  end
  local ol, ok_ol = UEBridge.SafeGetProperty(ch, "ObjectLock")
  if ok_ol and type(ol) == "boolean" and ol == true then
    UEBridge.SafeSetProperty(ch, "ObjectLock", false)
    actions[#actions + 1] = "ClearObjectLock"
  end
  if UEBridge.SafeInvoke(ch, "UnlockInteraction") then
    actions[#actions + 1] = "UnlockInteraction"
  end

  vehicle_entry_state.entering_started_at = nil
  vehicle_entry_state.last_recovery_at = UEBridge.now_sec()
  vehicle_entry_state.recovery_count = (vehicle_entry_state.recovery_count or 0) + 1
  if #actions > 0 then
    ModLog.Info(string.format(
      "MovementQoL (VEH-00) recovered stuck vehicle entry (reason=%s, actions=%s, total=%d).",
      tostring(reason),
      table.concat(actions, ","),
      vehicle_entry_state.recovery_count
    ))
    return true
  end
  return false
end

local function run_movement_watchdog()
  if not mod_cfg or not mod_cfg.MovementQoL.Enabled then
    return
  end
  local ch = UEBridge.GetLocalPlayerCharacter()
  if not UEBridge.IsValidObject(ch) then
    return
  end

  -- 1. Keep escort-sprint speed applied if EnableEscortMovementMode clamped MaxWalkSpeed while sprinting.
  if sprint_active and escort_active then
    if is_character_still_sprinting(ch) and is_character_still_escorting(ch) then
      apply_active_escort_sprint_boost(ch, get_move_comp(ch))
    end
  end

  -- 2. VEH-00: Watch for stuck IsEnteringOrExitingVehicle without sitting inside a vehicle.
  local ok_ent, is_ent = UEBridge.SafeInvoke(ch, "IsEnteringOrExitingVehicle")
  local ok_sit, is_sit = UEBridge.SafeInvoke(ch, "IsSittingInsideVehicle")
  local decision = PatrolRules.evaluate_vehicle_entry_stuck(vehicle_entry_state, {
    is_entering_or_exiting = (ok_ent and is_ent == true),
    is_seated_in_vehicle = (ok_sit and is_sit == true),
  }, UEBridge.now_sec())
  if decision.should_recover then
    recover_stuck_vehicle_entry(decision.reason)
  end
end

function MovementQoL.trigger_manual_vehicle_unlock()
  if not mod_cfg or not mod_cfg.MovementQoL.Enabled then
    return
  end
  local ch = UEBridge.GetLocalPlayerCharacter()
  if not UEBridge.IsValidObject(ch) then
    return
  end
  local ok_ent, is_ent = UEBridge.SafeInvoke(ch, "IsEnteringOrExitingVehicle")
  local dl, ok_dl = UEBridge.SafeGetProperty(ch, "DrivingLock")
  if (ok_ent and is_ent == true) or (ok_dl and dl == true) or UEBridge.IsValidObject(cached_enter_vehicle_ab) then
    local decision = PatrolRules.evaluate_vehicle_entry_stuck(vehicle_entry_state, {
      manual_trigger = true,
    }, UEBridge.now_sec())
    if decision.should_recover then
      recover_stuck_vehicle_entry(decision.reason)
    end
  end
end

function MovementQoL.init(cfg)
  mod_cfg = cfg
  sprint_seq = 0
  escort_seq = 0
  sprint_active = false
  escort_active = false
  saved_sprint_base_speed = nil
  applied_sprint_speed = nil
  saved_escort_base_speed = nil
  applied_escort_speed = nil
  saved_npc_base_speed = nil
  applied_npc_speed = nil
  saved_npc_sprint_base_speed = nil
  applied_npc_sprint_speed = nil
  patched_sprint_abilities = {}
  cached_enter_vehicle_ab = nil
  vehicle_entry_state = PatrolRules.create_vehicle_entry_guard_state()
  active_escorted_npc = nil
  vanilla_enter_rate = nil
  vanilla_exit_rate = nil

  if not cfg.MovementQoL.Enabled then
    ModLog.Debug("MovementQoL disabled in config.ini.")
    return
  end

  -- Patch EVERY newly spawned GA_Sprint_C instance on PlayerCharacters (Solo + Coop Host + Guest).
  UEBridge.SafeNotifyOnNewObject(SPRINT_ABILITY_CLASS, function(obj)
    UEBridge.SafeExecuteWithDelay(math.floor(150), function()
      if UEBridge.IsValidObject(obj) then
        unlock_sprint_while_escorting(obj)
      end
    end)
  end)

  UEBridge.SafeRegisterHook("QOL04.SprintActivate", SPRINT_ACTIVATE_HOOKS, function(self_ctx)
    unlock_sprint_while_escorting(self_ctx and self_ctx:get() or nil)
  end)
  UEBridge.SafeRegisterHook("QOL04.SprintStart", SPRINT_START_HOOKS, schedule_sprint_start)
  UEBridge.SafeRegisterHook("QOL04.SprintEnd", SPRINT_END_HOOKS, on_sprint_ended)
  UEBridge.SafeRegisterHook("QOL04.SprintEndAbility", SPRINT_END_ABILITY_HOOKS, on_sprint_ended)

  UEBridge.SafeRegisterHook("QOL04.EscortActivate", ESCORT_ACTIVATE_HOOKS, schedule_escort_start)
  UEBridge.SafeRegisterHook("QOL04.EscortStartAbility", ESCORT_START_ABILITY_HOOKS, schedule_escort_start)
  UEBridge.SafeRegisterHook("QOL04.EscortMoveMode", ESCORT_MOVE_MODE_HOOKS, nil, function(self_ctx)
    capture_escorted_npc(self_ctx and self_ctx:get() or nil)
    unlock_sprint_while_escorting(nil)
  end)
  UEBridge.SafeRegisterHook("QOL04.EscortEndAbility", ESCORT_END_ABILITY_HOOKS, on_escort_ended)
  UEBridge.SafeRegisterHook("QOL04.EscortStopAbility", ESCORT_STOP_ABILITY_HOOKS, on_escort_ended)

  UEBridge.SafeRegisterHook("QOL04.VehicleEnter", VEHICLE_ENTER_HOOKS, function(self_ctx)
    local ab = self_ctx and self_ctx:get() or nil
    if UEBridge.IsValidObject(ab) then
      cached_enter_vehicle_ab = ab
    end
    apply_vehicle_enter_exit_speed()
  end)
  UEBridge.SafeRegisterHook("QOL04.VehicleEnterEnd", VEHICLE_ENTER_END_HOOKS, function()
    cached_enter_vehicle_ab = nil
  end)
  UEBridge.SafeRegisterHook("QOL04.VehicleDriverExit", VEHICLE_DRIVER_EXIT_HOOKS, apply_vehicle_enter_exit_speed)
  UEBridge.SafeRegisterHook("QOL04.VehicleCodriverExit", VEHICLE_CODRIVER_EXIT_HOOKS, apply_vehicle_enter_exit_speed)

  UEBridge.SafeRegisterHook("QOL04.ClientRestart", CLIENT_RESTART_HOOKS, nil, function()
    patched_sprint_abilities = {}
    cached_enter_vehicle_ab = nil
    UEBridge.SafeExecuteWithDelay(math.floor(1200), function()
      unlock_sprint_while_escorting(nil)
    end)
  end)

  UEBridge.RegisterNativeUnstuckHandler("MovementQoL.VehicleEntryUnlock", MovementQoL.trigger_manual_vehicle_unlock)
  UEBridge.StartLoop("MovementQoL.Watchdog", math.floor(500), run_movement_watchdog)
end

return MovementQoL
