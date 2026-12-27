-- Pure Lua INI configuration parser and schema validator for PatrolFixAndQoL.
-- Layer: src/Logic/ (zero engine or loader dependencies).

local ConfigParser = {}

ConfigParser.SCHEMA = {
  General = {
    Enabled = { type = "bool", default = true },
    ShowStartupBanner = { type = "bool", default = true },
    ShowLoadedIndicator = { type = "bool", default = true },
    IndicatorMode = { type = "string", default = "permanent", allowed = { permanent = true, temporary = true } },
    IndicatorDurationSec = { type = "number", default = 8.0, min_safe = 1.0 },
  },
  OnFootInputFix = {
    Enabled = { type = "bool", default = true },
    AutoRecoverOnTimeout = { type = "bool", default = true },
    AutoRecoverOnToolSwitch = { type = "bool", default = true },
    AutoRecoverOrphanCursor = { type = "bool", default = false },
    OrphanCursorGreetWindowSec = { type = "number", default = 10.0, min_safe = 0.0 },
    GreetLockTimeoutSec = { type = "number", default = 3.5, min_safe = 0.1 },
    RecoveryCooldownSec = { type = "number", default = 2.0, min_safe = 0.0 },
    RestoreGameOnlyInputMode = { type = "bool", default = true },
  },
  VehicleSearch = {
    Enabled = { type = "bool", default = true },
    Mode = { type = "string", default = "instant", allowed = { sequential = true, instant = true } },
    SequentialDelayMs = { type = "number", default = 350, min_safe = 0 },
    IncludeTrunk = { type = "bool", default = true },
    IncludeTrucks = { type = "bool", default = true },
    RequireJustifiedSearch = { type = "bool", default = true },
    MaxSlotsPerSearch = { type = "number", default = 5, min_safe = 1 },
    AllowGuestRequest = { type = "bool", default = false },
  },
  ShiftResumeFix = {
    Enabled = { type = "bool", default = true },
    ActionMode = { type = "string", default = "transition", allowed = { transition = true, suppress_only = true } },
    ResumeDetectionWindowSec = { type = "number", default = 15.0, min_safe = 0.0 },
    SuppressStaleShiftOverReminder = { type = "bool", default = true },
  },
  ShiftEndFix = {
    Enabled = { type = "bool", default = true },
    AutoClearStuckTerminalTag = { type = "bool", default = true },
    AllowEarlyEndInCareer = { type = "bool", default = false },
    ForceEndCooldownSec = { type = "number", default = 5.0, min_safe = 0.0 },
  },
  ShiftQoL = {
    Enabled = { type = "bool", default = true },
    FixDurationSelector = { type = "bool", default = true },
    RecoverMissingPatrolCar = { type = "bool", default = true },
    PatrolCarCheckDelaySec = { type = "number", default = 4.0, min_safe = 0.5 },
  },
  AccidentFixes = {
    Enabled = { type = "bool", default = true },
    AllowOfficerTowFallback = { type = "bool", default = true },
    RelaxWinchDistance = { type = "bool", default = true },
    WinchMaxDistanceMultiplier = { type = "number", default = 1.0, min_safe = 0.5 },
    PreserveAccidentReportLink = { type = "bool", default = true },
    PreserveWantedStatusAcrossAccidents = { type = "bool", default = true },
    ReportLinkCacheTtlSec = { type = "number", default = 300.0, min_safe = 30.0 },
    ReportRescueCooldownSec = { type = "number", default = 3.0, min_safe = 0.0 },
  },
  CalloutFilter = {
    Enabled = { type = "bool", default = true },
    AllowAccidents = { type = "bool", default = true },
    AllowCrimes = { type = "bool", default = true },
    AllowTraffic = { type = "bool", default = true },
    AllowDrugs = { type = "bool", default = true },
    AllowDisorder = { type = "bool", default = true },
    AllowFirstAid = { type = "bool", default = true },
    AllowBorder = { type = "bool", default = true },
    LogFilteredCallouts = { type = "bool", default = true },
  },
  PatrolZone = {
    Enabled = { type = "bool", default = true },
    GraceDuringPursuit = { type = "bool", default = true },
    GraceDuringActiveEncounter = { type = "bool", default = true },
    PursuitGraceDurationSec = { type = "number", default = 45.0, min_safe = 0.0 },
    ExtraBufferRadiusMeters = { type = "number", default = 75.0, min_safe = 0.0 },
    SuppressOutOfZoneWarningDuringGrace = { type = "bool", default = true },
    ExtendServerJurisdictionBuffer = { type = "bool", default = true },
    KeepTrafficStopsInPatrolZone = { type = "bool", default = true },
    EnforceJurisdictionForFleeingVehicles = { type = "bool", default = true },
  },
  Unstuck = {
    Enabled = { type = "bool", default = true },
    AutoFallGuard = { type = "bool", default = true },
    FallThresholdZ = { type = "number", default = -500.0 },
    SafeLiftOffsetZ = { type = "number", default = 120.0 },
    SampleIntervalSec = { type = "number", default = 2.0, min_safe = 0.1 },
    MinRecordDistanceCm = { type = "number", default = 150.0, min_safe = 0.0 },
    MaxHistoryPositions = { type = "number", default = 10, min_safe = 1 },
    TeleportCooldownSec = { type = "number", default = 3.0, min_safe = 0.0 },
  },
  BackupUnstuck = {
    Enabled = { type = "bool", default = true },
    AutoUnstuckStalledService = { type = "bool", default = false },
    StallTimeoutSec = { type = "number", default = 45.0, min_safe = 2.0 },
    StallMinMoveCm = { type = "number", default = 120.0, min_safe = 1.0 },
    ActiveSceneSafeRadiusCm = { type = "number", default = 2500.0, min_safe = 0.0 },
    ManualMaxDistanceCm = { type = "number", default = 15000.0, min_safe = 100.0 },
    WatchIntervalSec = { type = "number", default = 3.0, min_safe = 0.5 },
    ActionMode = {
      type = "string",
      default = "nudge_or_reset",
      allowed = { nudge_or_reset = true, reset_only = true, despawn_fallback = true },
    },
    IncludeTowTruck = { type = "bool", default = true },
    IncludeArrestTransport = { type = "bool", default = true },
    IncludeAmbulance = { type = "bool", default = true },
    ManualCooldownSec = { type = "number", default = 4.0, min_safe = 0.0 },
  },
  ConductPointsGuard = {
    Enabled = { type = "bool", default = true },
    GuardFriskIllegalWeapon = { type = "bool", default = true },
    GuardPostReleaseTow = { type = "bool", default = true },
    PostReleaseTowGraceSec = { type = "number", default = 20.0, min_safe = 0.0 },
    GuardAimPedestrianCross = { type = "bool", default = true },
    AimCrossGraceMs = { type = "number", default = 800, min_safe = 0 },
    GuardSelfDefenseDriverVehicle = { type = "bool", default = true },
    GuardLegalSearchDrugs = { type = "bool", default = true },
    GuardHeroinDuiOverlap = { type = "bool", default = true },
    GuardWarrantAndStolenId = { type = "bool", default = true },
    GuardAccidentDuiAndStolenCar = { type = "bool", default = true },
    GuardTaserLastSecondSurrender = { type = "bool", default = true },
    NoConductPointLoss = { type = "bool", default = false },
    LogSuppressedPenalties = { type = "bool", default = true },
  },
  PrecinctDoorFix = {
    Enabled = { type = "bool", default = true },
    AutoRecoverStuckDoor = { type = "bool", default = true },
    TriggerDistanceCm = { type = "number", default = 350.0, min_safe = 50.0 },
    StuckDoorDelaySec = { type = "number", default = 2.5, min_safe = 0.5 },
    CooldownSec = { type = "number", default = 3.0, min_safe = 0.5 },
    StreamingRetryCooldownSec = { type = "number", default = 5.0, min_safe = 1.0 },
    SupportBorderDoors = { type = "bool", default = true },
    SupportBorderBarriers = { type = "bool", default = true },
    MakeAllHoldingCellsUsable = { type = "bool", default = true },
  },
  CoopSyncFix = {
    Enabled = { type = "bool", default = true },
    FixBackgroundCheckSync = { type = "bool", default = true },
    FixAlprClientSync = { type = "bool", default = true },
    ResyncVehicleFire = { type = "bool", default = true },
    ResyncRagdollNpc = { type = "bool", default = true },
    SharePointsAtAnyDistance = { type = "bool", default = true },
    BackgroundCheckRefreshDelayMs = { type = "number", default = 250, min_safe = 50 },
    BackgroundCheckSecondRefreshDelayMs = { type = "number", default = 800, min_safe = 100 },
    RagdollResyncDelayMs = { type = "number", default = 1500, min_safe = 200 },
    RagdollMaxDriftCm = { type = "number", default = 150.0, min_safe = 30.0 },
    SyncCooldownSec = { type = "number", default = 2.0, min_safe = 0.2 },
  },
  QuickRepairGuard = {
    Enabled = { type = "bool", default = true },
    BlockPauseDuringQuickRepair = { type = "bool", default = true },
    QuickRepairGuardWindowSec = { type = "number", default = 8.0, min_safe = 1.0 },
    QuickRepairStuckTimeoutSec = { type = "number", default = 15.0, min_safe = 3.0 },
    AutoReleaseStuckLocks = { type = "bool", default = true },
  },
  MovementQoL = {
    Enabled = { type = "bool", default = true },
    SprintSpeedMultiplier = { type = "number", default = 1.0, min_safe = 0.1 },
    EscortSpeedMultiplier = { type = "number", default = 1.0, min_safe = 0.1 },
    AllowSprintWhileEscorting = { type = "bool", default = true },
    VehicleEnterExitSpeedMultiplier = { type = "number", default = 1.0, min_safe = 0.5 },
    ApplyToEscortedNpc = { type = "bool", default = true },
    RestoreVanillaOnEnd = { type = "bool", default = true },
  },
  SuspectFix = {
    Enabled = { type = "bool", default = true },
    SuppressLostSuspectAfterHandover = { type = "bool", default = true },
    SuppressEscapedForHandcuffedSuspects = { type = "bool", default = true },
    FreezeArrestedNpcOnTransportArrival = { type = "bool", default = true },
    DeduplicateOpenWarrantPersonas = { type = "bool", default = true },
    HandoverGraceSec = { type = "number", default = 30.0, min_safe = 0.0 },
    AutoResetStuckDetain = { type = "bool", default = false },
    DetainStuckTimeoutSec = { type = "number", default = 12.0, min_safe = 1.0 },
    ResetNpcCooldownSec = { type = "number", default = 3.0, min_safe = 0.0 },
  },
  LoadingScreenGuard = {
    Enabled = { type = "bool", default = true },
    AutoRecoverInfiniteLoading = { type = "bool", default = true },
    InfiniteLoadingTimeoutSec = { type = "number", default = 25.0, min_safe = 10.0 },
    RecoveryCooldownSec = { type = "number", default = 5.0, min_safe = 1.0 },
    MaxAutoRetries = { type = "number", default = 3, min_safe = 1 },
    UnblockAsyncWaitPopup = { type = "bool", default = true },
    UnblockCoopClientWait = { type = "bool", default = true },
  },
  DialogueSkipFix = {
    Enabled = { type = "bool", default = true },
    AlwaysAllowDialogueSkip = { type = "bool", default = true },
    MinLineDurationSec = { type = "number", default = 0.05, min_safe = 0.0 },
    PauseBetweenLinesSec = { type = "number", default = 0.05, min_safe = 0.0 },
    StopAudioOnSkip = { type = "bool", default = true },
    FastSkipShiftReport = { type = "bool", default = true },
    SkipCooldownSec = { type = "number", default = 0.25, min_safe = 0.05 },
  },
  DrivingHudQoL = {
    Enabled = { type = "bool", default = true },
    ShowMinimapInFirstPerson = { type = "bool", default = true },
    ShowSpeedometerInFirstPerson = { type = "bool", default = true },
    AutoHideMinimapInFocusMode = { type = "bool", default = true },
    DisableVehicleCameraAutoRecenter = { type = "bool", default = false },
  },
  NpcNotebook = {
    Enabled = { type = "bool", default = true },
    CaptureIntuitionClues = { type = "bool", default = true },
    CaptureDocumentChecks = { type = "bool", default = true },
    CaptureDuiAndSearchResults = { type = "bool", default = true },
    ShowWhenEmpty = { type = "bool", default = true },
    MaxEntriesPerNpc = { type = "number", default = 8, min_safe = 1 },
    MaxTrackedNpcs = { type = "number", default = 32, min_safe = 4 },
    EntryTtlSec = { type = "number", default = 900.0, min_safe = 60.0 },
  },
  ActionCancel = {
    Enabled = { type = "bool", default = true },
    CancelOnEscape = { type = "bool", default = true },
    AllowCancelDocuments = { type = "bool", default = true },
    AllowCancelDuiAndSearch = { type = "bool", default = true },
    AllowCancelInterviewsAndReports = { type = "bool", default = true },
    AllowCancelGreet = { type = "bool", default = true },
    StopDialogueAndMontage = { type = "bool", default = true },
    CancelCooldownSec = { type = "number", default = 0.5, min_safe = 0.1 },
  },
  VehicleLightsQoL = {
    Enabled = { type = "bool", default = true },
    KeepSpotlightsOnExit = { type = "bool", default = true },
    KeepMatrixSignOnExit = { type = "bool", default = true },
    BoostFlashlightOutsideFocus = { type = "bool", default = true },
    FlashlightIntensityMultiplier = { type = "number", default = 2.2, min_safe = 1.0 },
    FlashlightRangeMultiplier = { type = "number", default = 1.6, min_safe = 1.0 },
    BoostPatrolSpotlights = { type = "bool", default = true },
    SpotlightIntensityMultiplier = { type = "number", default = 1.5, min_safe = 1.0 },
    SpotlightRangeMultiplier = { type = "number", default = 1.5, min_safe = 1.0 },
  },
  TrunkEquipmentFix = {
    Enabled = { type = "bool", default = true },
    PreventEmptyBigToolBug = { type = "bool", default = true },
    RecoverCheckDelayMs = { type = "number", default = 600, min_safe = 100 },
    RecoverCooldownSec = { type = "number", default = 2.0, min_safe = 0.5 },
  },
  Multiplayer = {
    BothPlayersHaveMod = { type = "bool", default = true },
    EnableClientModulesInCoop = { type = "bool", default = true },
    EnableHostModulesInCoop = { type = "bool", default = true },
    LogAuthorityDecisions = { type = "bool", default = true },
  },
  Performance = {
    WatchdogIntervalMs = { type = "number", default = 500, min_safe = 50 },
    ObjectCacheTtlSec = { type = "number", default = 10.0, min_safe = 0.5 },
  },
  Debug = {
    FullLogging = { type = "bool", default = false },
    DumpLiveTargets = { type = "bool", default = true },
    ProbeDelaySec = { type = "number", default = 3.0, min_safe = 0.0 },
  },
}

local function trim(text)
  if type(text) ~= "string" then
    return ""
  end
  return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function strip_utf8_bom(text)
  if type(text) == "string" and text:sub(1, 3) == "\239\187\191" then
    return text:sub(4)
  end
  return text
end

local function strip_inline_comment(value)
  local in_quote = false
  local quote_char = nil
  for i = 1, #value do
    local ch = value:sub(i, i)
    if in_quote then
      if ch == quote_char then
        in_quote = false
        quote_char = nil
      end
    else
      if ch == '"' or ch == "'" then
        in_quote = true
        quote_char = ch
      elseif ch == ";" or ch == "#" then
        return trim(value:sub(1, i - 1))
      end
    end
  end
  return trim(value)
end

local function unquote(value)
  if #value >= 2 then
    local first = value:sub(1, 1)
    local last = value:sub(-1)
    if (first == '"' and last == '"') or (first == "'" and last == "'") then
      return value:sub(2, -2)
    end
  end
  return value
end

function ConfigParser.parse_bool(raw)
  if type(raw) == "boolean" then
    return raw, true
  end
  local lowered = string.lower(trim(tostring(raw or "")))
  if lowered == "true" or lowered == "1" or lowered == "yes" or lowered == "on" then
    return true, true
  end
  if lowered == "false" or lowered == "0" or lowered == "no" or lowered == "off" then
    return false, true
  end
  return nil, false
end

function ConfigParser.parse_number(raw)
  local num = tonumber(trim(tostring(raw or "")))
  if num == nil or num ~= num or num == math.huge or num == -math.huge then
    return nil, false
  end
  return num, true
end

function ConfigParser.build_defaults()
  local cfg = {}
  for section, fields in pairs(ConfigParser.SCHEMA) do
    cfg[section] = {}
    for key, meta in pairs(fields) do
      cfg[section][key] = meta.default
    end
  end
  return cfg
end

local function build_schema_lookup()
  local sec_map = {}
  local key_maps = {}
  for section, fields in pairs(ConfigParser.SCHEMA) do
    local lower_sec = string.lower(section)
    sec_map[lower_sec] = section
    key_maps[section] = {}
    for key in pairs(fields) do
      key_maps[section][string.lower(key)] = key
    end
  end
  return sec_map, key_maps
end

function ConfigParser.parse_text(text)
  local raw_sections = {}
  local warnings = {}
  if type(text) ~= "string" then
    return raw_sections, { "Config content was not a string; falling back to defaults." }
  end

  local cleaned = strip_utf8_bom(text)
  local current_section = nil
  local line_num = 0
  for line in (cleaned .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    line_num = line_num + 1
    local stripped = trim(line)
    if stripped ~= "" and stripped:sub(1, 1) ~= ";" and stripped:sub(1, 1) ~= "#" then
      if stripped:sub(1, 1) == "[" then
        local section_part = strip_inline_comment(stripped)
        local section_name = section_part:match("^%[([^%]]+)%]$")
        if section_name then
          current_section = trim(section_name)
          if not raw_sections[current_section] then
            raw_sections[current_section] = {}
          end
        else
          warnings[#warnings + 1] = string.format("Ignored malformed section header on line %d in config.ini.", line_num)
        end
      else
        local key, val = stripped:match("^([^=]+)=(.*)$")
        if key and current_section then
          key = trim(key)
          val = unquote(strip_inline_comment(val))
          raw_sections[current_section][key] = val
        else
          warnings[#warnings + 1] = string.format("Ignored malformed line %d in config.ini.", line_num)
        end
      end
    end
  end

  return raw_sections, warnings
end

function ConfigParser.validate_and_merge(raw_sections)
  local cfg = ConfigParser.build_defaults()
  local warnings = {}

  if type(raw_sections) ~= "table" then
    return cfg, warnings
  end

  local sec_map, key_maps = build_schema_lookup()

  for raw_sec_name, user_sec in pairs(raw_sections) do
    local canon_sec = sec_map[string.lower(tostring(raw_sec_name))]
    if not canon_sec then
      warnings[#warnings + 1] = string.format("Unknown section [%s] in config.ini; ignored.", tostring(raw_sec_name))
    elseif type(user_sec) == "table" then
      local fields = ConfigParser.SCHEMA[canon_sec]
      local key_lookup = key_maps[canon_sec]
      for raw_key, raw_val in pairs(user_sec) do
        local canon_key = key_lookup[string.lower(tostring(raw_key))]
        if not canon_key then
          warnings[#warnings + 1] = string.format(
            "Unknown key '%s' in section [%s] of config.ini; ignored.",
            tostring(raw_key),
            canon_sec
          )
        else
          local meta = fields[canon_key]
          if meta.type == "bool" then
            local parsed, ok = ConfigParser.parse_bool(raw_val)
            if ok then
              cfg[canon_sec][canon_key] = parsed
            else
              warnings[#warnings + 1] = string.format(
                "[%s] %s='%s' is not a valid boolean; using default %s.",
                canon_sec, canon_key, tostring(raw_val), tostring(meta.default)
              )
            end
          elseif meta.type == "number" then
            local parsed, ok = ConfigParser.parse_number(raw_val)
            if not ok then
              warnings[#warnings + 1] = string.format(
                "[%s] %s='%s' is not a valid number; using default %s.",
                canon_sec, canon_key, tostring(raw_val), tostring(meta.default)
              )
            elseif meta.min_safe ~= nil and parsed < meta.min_safe then
              warnings[#warnings + 1] = string.format(
                "[%s] %s=%s is below crash-safe minimum %s; using default %s.",
                canon_sec, canon_key, tostring(parsed), tostring(meta.min_safe), tostring(meta.default)
              )
            else
              cfg[canon_sec][canon_key] = parsed
            end
          else
            local str_val = trim(tostring(raw_val))
            if meta.allowed then
              local lowered = string.lower(str_val)
              if meta.allowed[lowered] then
                cfg[canon_sec][canon_key] = lowered
              else
                warnings[#warnings + 1] = string.format(
                  "[%s] %s='%s' is unsupported; using default '%s'.",
                  canon_sec, canon_key, str_val, tostring(meta.default)
                )
              end
            else
              cfg[canon_sec][canon_key] = str_val
            end
          end
        end
      end
    end
  end

  return cfg, warnings
end

function ConfigParser.load_from_string(text)
  local raw, parse_warnings = ConfigParser.parse_text(text)
  local cfg, val_warnings = ConfigParser.validate_and_merge(raw)
  local all_warnings = {}
  for _, w in ipairs(parse_warnings) do
    all_warnings[#all_warnings + 1] = w
  end
  for _, w in ipairs(val_warnings) do
    all_warnings[#all_warnings + 1] = w
  end
  return cfg, all_warnings
end

function ConfigParser.load_from_file(path)
  local handle, err = io.open(path, "r")
  if not handle then
    local cfg = ConfigParser.build_defaults()
    return cfg, { string.format("Could not open config '%s' (%s); using built-in defaults.", tostring(path), tostring(err)) }, false
  end
  local content = handle:read("*a")
  handle:close()
  local cfg, warnings = ConfigParser.load_from_string(content)
  return cfg, warnings, true
end

function ConfigParser.summarize_modules(cfg)
  local ordered = {
    { name = "OnFootInputFix", enabled = cfg.OnFootInputFix.Enabled },
    { name = "VehicleSearch", enabled = cfg.VehicleSearch.Enabled },
    { name = "ShiftResumeFix", enabled = cfg.ShiftResumeFix.Enabled },
    { name = "ShiftEndFix", enabled = cfg.ShiftEndFix.Enabled },
    { name = "ShiftQoL", enabled = cfg.ShiftQoL.Enabled },
    { name = "AccidentFixes", enabled = cfg.AccidentFixes.Enabled },
    { name = "CalloutFilter", enabled = cfg.CalloutFilter.Enabled },
    { name = "PatrolZone", enabled = cfg.PatrolZone.Enabled },
    { name = "Unstuck", enabled = cfg.Unstuck.Enabled },
    { name = "BackupUnstuck", enabled = cfg.BackupUnstuck.Enabled },
    { name = "ConductPointsGuard", enabled = cfg.ConductPointsGuard.Enabled },
    { name = "PrecinctDoorFix", enabled = cfg.PrecinctDoorFix.Enabled },
    { name = "CoopSyncFix", enabled = cfg.CoopSyncFix.Enabled },
    { name = "QuickRepairGuard", enabled = cfg.QuickRepairGuard.Enabled },
    { name = "MovementQoL", enabled = cfg.MovementQoL.Enabled },
    { name = "SuspectFix", enabled = cfg.SuspectFix.Enabled },
    { name = "LoadingScreenGuard", enabled = cfg.LoadingScreenGuard.Enabled },
    { name = "DialogueSkipFix", enabled = cfg.DialogueSkipFix.Enabled },
    { name = "DrivingHudQoL", enabled = cfg.DrivingHudQoL.Enabled },
    { name = "NpcNotebook", enabled = cfg.NpcNotebook.Enabled },
    { name = "ActionCancel", enabled = cfg.ActionCancel.Enabled },
    { name = "VehicleLightsQoL", enabled = cfg.VehicleLightsQoL.Enabled },
    { name = "TrunkEquipmentFix", enabled = cfg.TrunkEquipmentFix.Enabled },
    { name = "StatusIndicator", enabled = cfg.General.ShowLoadedIndicator },
    { name = "LiveProbe", enabled = cfg.Debug.DumpLiveTargets },
  }
  local parts = {}
  for _, item in ipairs(ordered) do
    parts[#parts + 1] = item.name .. "=" .. (item.enabled and "ON" or "OFF")
  end
  return table.concat(parts, ", ")
end

return ConfigParser
