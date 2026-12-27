-- Entry point for PatrolFixAndQoL (UE4SS Lua mod for Police Simulator: Patrol Officers / Boston, UE 4.27).
-- Loads config.ini, enforces clean Logic/Hooks separation, and initializes enabled modules safely.

local MOD_NAME = "PatrolFixAndQoL"
local MOD_VERSION = "0.4.9"

local function has_config_at(dir)
  if type(dir) ~= "string" or dir == "" then
    return false
  end
  local f = io.open(dir .. "/config.ini", "r")
  if f then
    f:close()
    return true
  end
  return false
end

-- Verify io.open(root .. "/config.ini") with clean fallback candidates.
local function resolve_mod_root()
  local source = debug.getinfo(1, "S").source or ""
  if source:sub(1, 1) == "@" then
    source = source:sub(2)
  end
  source = source:gsub("\\", "/")
  local scripts_dir = source:match("^(.*)/[^/]+$") or "."
  local parent_root = scripts_dir:match("^(.*)/[^/]+$") or "."

  local candidates = {
    parent_root,
    scripts_dir,
    "ue4ss/Mods/" .. MOD_NAME,
    "Mods/" .. MOD_NAME,
    ".",
  }
  for _, candidate in ipairs(candidates) do
    if has_config_at(candidate) then
      return candidate
    end
  end
  return parent_root
end

-- Deduplicate package.path entries across UE4SS HotReloads in the same Lua VM.
local function ensure_package_path_entries(entries)
  local current = package.path or ""
  local to_prepend = {}
  for _, entry in ipairs(entries) do
    if entry ~= "" and not current:find(entry, 1, true) then
      to_prepend[#to_prepend + 1] = entry
    end
  end
  if #to_prepend > 0 then
    package.path = table.concat(to_prepend, ";") .. ";" .. current
  end
end

local MOD_ROOT = resolve_mod_root()
ensure_package_path_entries({
  MOD_ROOT .. "/src/Logic/?.lua",
  MOD_ROOT .. "/src/Hooks/?.lua",
})

local ConfigParser = require("config_parser")
local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local InputFix = require("input_fix")
local VehicleSearch = require("vehicle_search")
local ShiftFixes = require("shift_fixes")
local AccidentFixes = require("accident_fixes")
local CalloutFilter = require("callout_filter")
local PatrolZone = require("patrol_zone")
local Unstuck = require("unstuck")
local BackupUnstuck = require("backup_unstuck")
local ConductPointsGuard = require("cp_guard")
local PrecinctDoorFix = require("precinct_door_fix")
local CoopSyncFix = require("coop_sync_fix")
local QuickRepairGuard = require("quick_repair_guard")
local MovementQoL = require("movement_qol")
local SuspectFix = require("suspect_fix")
local LoadingScreenGuard = require("loading_guard")
local DialogueSkipFix = require("dialogue_skip_fix")
local DrivingHudQoL = require("driving_hud_qol")
local NpcNotebook = require("npc_notebook")
local ActionCancel = require("action_cancel")
local VehicleLightsQoL = require("vehicle_lights_qol")
local TrunkEquipmentFix = require("trunk_equipment_fix")
local StatusIndicator = require("status_indicator")
local LiveProbe = require("live_probe")

local config_path = MOD_ROOT .. "/config.ini"
local cfg, config_warnings, loaded_from_disk = ConfigParser.load_from_file(config_path)

ModLog.init(cfg.Debug)

for _, warning in ipairs(config_warnings) do
  ModLog.Warn(warning)
end

if not cfg.General.Enabled then
  ModLog.Info(string.format("%s v%s loaded but disabled ([General] Enabled = false).", MOD_NAME, MOD_VERSION))
  return
end

if cfg.General.ShowStartupBanner then
  ModLog.Info(string.format(
    "%s v%s initialized (config=%s) | Modules: %s",
    MOD_NAME,
    MOD_VERSION,
    loaded_from_disk and "config.ini" or "defaults",
    ConfigParser.summarize_modules(cfg)
  ))
end

UEBridge.init(cfg)

local modules = {
  { name = "StatusIndicator", init = StatusIndicator.init },
  { name = "LiveProbe", init = LiveProbe.init },
  { name = "OnFootInputFix", init = InputFix.init },
  { name = "VehicleSearch", init = VehicleSearch.init },
  { name = "ShiftFixes", init = ShiftFixes.init },
  { name = "AccidentFixes", init = AccidentFixes.init },
  { name = "CalloutFilter", init = CalloutFilter.init },
  { name = "PatrolZone", init = PatrolZone.init },
  { name = "Unstuck", init = Unstuck.init },
  { name = "BackupUnstuck", init = BackupUnstuck.init },
  { name = "ConductPointsGuard", init = ConductPointsGuard.init },
  { name = "PrecinctDoorFix", init = PrecinctDoorFix.init },
  { name = "CoopSyncFix", init = CoopSyncFix.init },
  { name = "QuickRepairGuard", init = QuickRepairGuard.init },
  { name = "MovementQoL", init = MovementQoL.init },
  { name = "SuspectFix", init = SuspectFix.init },
  { name = "LoadingScreenGuard", init = LoadingScreenGuard.init },
  { name = "DialogueSkipFix", init = DialogueSkipFix.init },
  { name = "DrivingHudQoL", init = DrivingHudQoL.init },
  { name = "NpcNotebook", init = NpcNotebook.init },
  { name = "ActionCancel", init = ActionCancel.init },
  { name = "VehicleLightsQoL", init = VehicleLightsQoL.init },
  { name = "TrunkEquipmentFix", init = TrunkEquipmentFix.init },
}

for _, mod in ipairs(modules) do
  local ok, err = pcall(mod.init, cfg, MOD_ROOT, MOD_NAME, MOD_VERSION)
  if not ok then
    ModLog.Error(string.format("Module '%s' failed during init: %s", mod.name, tostring(err)))
  end
end
