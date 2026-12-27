-- Structured, anti-spam logger for PatrolFixAndQoL.
-- Layer: src/Hooks/ (UE4SS Lua logging helper).

local ModLog = {}

local PREFIX = "[PatrolFixAndQoL]"
local full_logging = false
local once_registry = {}
local changed_registry = {}

local function emit(level, message)
  local line = string.format("%s[%s] %s\n", PREFIX, level, tostring(message))
  pcall(print, line)
end

function ModLog.init(debug_cfg)
  full_logging = (type(debug_cfg) == "table") and (debug_cfg.FullLogging == true) or false
  once_registry = {}
  changed_registry = {}
end

function ModLog.set_full_logging(enabled)
  full_logging = enabled == true
end

function ModLog.Info(message)
  emit("INFO", message)
end

function ModLog.Warn(message)
  emit("WARN", message)
end

function ModLog.Error(message)
  emit("ERROR", message)
end

function ModLog.Debug(message)
  if full_logging then
    emit("DEBUG", message)
  end
end

function ModLog.Once(key, level, message)
  local id = tostring(key)
  if once_registry[id] then
    return false
  end
  once_registry[id] = true
  if level == "DEBUG" then
    ModLog.Debug(message)
  elseif level == "WARN" then
    ModLog.Warn(message)
  elseif level == "ERROR" then
    ModLog.Error(message)
  else
    ModLog.Info(message)
  end
  return true
end

function ModLog.Changed(key, value, level, message)
  local id = tostring(key)
  if changed_registry[id] == value then
    return false
  end
  changed_registry[id] = value
  if level == "DEBUG" then
    ModLog.Debug(message)
  elseif level == "WARN" then
    ModLog.Warn(message)
  elseif level == "ERROR" then
    ModLog.Error(message)
  else
    ModLog.Info(message)
  end
  return true
end

return ModLog
