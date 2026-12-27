-- Safe UE4SS bridge: pointer validation, callable userdata UFunction invocation,
-- FName conversion, Host/Guest network authority, PostCallback hooks, HotReload lifecycle,
-- permanent ClientRestart cache invalidation, native Pause-menu Unstuck integration, and object watchers.
-- Layer: src/Hooks/.

local ModLog = require("mod_log")

local ok_ueh, UEHelpers = pcall(require, "UEHelpers")
if not ok_ueh then
  UEHelpers = nil
end

local UEBridge = {}

-- Persistent state across UE4SS HotReload so old hooks, native integrations, and scheduled loops stay clean.
local SHARED_KEY = "__PatrolFixAndQoL_UEBridge"
local shared = rawget(_G, SHARED_KEY)
if type(shared) ~= "table" then
  shared = {
    generation = 0,
    active_hooks = {},
    cache_hook = nil,
    captured_local_pc = nil,
    native_unstuck_handlers = {},
    new_object_hooks = {},
    new_object_listeners = {},
    scheduler_handle = nil,
    scheduled_loops = {},
  }
  _G[SHARED_KEY] = shared
end

shared.active_hooks = shared.active_hooks or {}
shared.native_unstuck_handlers = shared.native_unstuck_handlers or {}
shared.new_object_hooks = shared.new_object_hooks or {}
shared.new_object_listeners = shared.new_object_listeners or {}
shared.scheduled_loops = shared.scheduled_loops or {}

local object_cache = {}
local authority_cache = nil
local deferred_hooks = {}
local deferred_retry_cursor = 1
local global_cfg = nil
local SCHEDULER_TICK_MS = 1000
local AUTHORITY_CACHE_TTL_SEC = 3.0
local MISS_CACHE_TTL_SEC = 15.0
local MAX_DEFERRED_ATTEMPTS_PER_WORLD = 3
local MAX_ATTACHES_PER_RETRY_TICK = 40
local MAX_MISSES_PER_RETRY_TICK = 2

local function now_sec()
  return os.clock()
end

function UEBridge.now_sec()
  return now_sec()
end

function UEBridge.GetGeneration()
  return shared.generation
end

-- UE4SS v4.0.0: UnregisterHook(string UFunction_Name, integer PreCallbackId, integer PostCallbackId).
-- Never pass info.pre_id in place of PostCallbackId when post_id is nil.
local function unregister_hook_record(info)
  if type(info) ~= "table" or not info.path then
    return
  end
  if UnregisterHook == nil then
    return
  end
  if info.pre_id ~= nil then
    local post_id = (type(info.post_id) == "number") and info.post_id or 0
    pcall(UnregisterHook, info.path, info.pre_id, post_id)
  end
end

local function unregister_cache_hook()
  if shared.cache_hook ~= nil then
    unregister_hook_record(shared.cache_hook)
    shared.cache_hook = nil
  end
end

local function cancel_scheduler_handle()
  if shared.scheduler_handle ~= nil then
    if CancelDelayedAction ~= nil and type(shared.scheduler_handle) == "number" then
      pcall(CancelDelayedAction, shared.scheduler_handle)
    end
    shared.scheduler_handle = nil
  end
end

function UEBridge.Shutdown()
  shared.generation = (shared.generation or 0) + 1
  cancel_scheduler_handle()
  if ClearAllDelayedActions ~= nil then
    pcall(ClearAllDelayedActions)
  end
  shared.scheduled_loops = {}
  for _, info in pairs(shared.active_hooks) do
    unregister_hook_record(info)
  end
  shared.active_hooks = {}
  unregister_cache_hook()
  shared.captured_local_pc = nil
  shared.last_world_name = nil
  shared.native_unstuck_handlers = {}
  shared.new_object_listeners = {}
  deferred_hooks = {}
  deferred_retry_cursor = 1
  object_cache = {}
  authority_cache = nil
end

local function count_pending_hooks()
  local n = 0
  for _, entry in ipairs(deferred_hooks) do
    if not shared.active_hooks[entry.hook_id] then
      n = n + 1
    end
  end
  return n
end

local function count_retryable_pending_hooks()
  local n = 0
  for _, entry in ipairs(deferred_hooks) do
    if not shared.active_hooks[entry.hook_id] and (entry.attempts or 0) < MAX_DEFERRED_ATTEMPTS_PER_WORLD then
      n = n + 1
    end
  end
  return n
end

local function reset_deferred_hook_attempts()
  for _, entry in ipairs(deferred_hooks) do
    if not shared.active_hooks[entry.hook_id] then
      entry.attempts = 0
    end
  end
  deferred_retry_cursor = 1
end

local retry_deferred_hooks
local ensure_deferred_retry_loop

-- Permanent ClientRestart hook dedicated to world-change cache invalidation and exact local PlayerController capture.
-- Entering/exiting a patrol car triggers ClientRestart in the SAME world: never wipe caches or re-arm deferred hooks in-world.
local function ensure_permanent_cache_invalidator()
  if shared.cache_hook ~= nil or RegisterHook == nil then
    return
  end
  local gen = shared.generation
  local path = "/Script/Engine.PlayerController:ClientRestart"
  local ok_cr, pre_id, post_id = pcall(RegisterHook, path, function(self_ctx)
    if shared.generation ~= gen then
      return
    end
    local cr_pc = nil
    if self_ctx ~= nil then
      local ok_get, pc_obj = pcall(function()
        return self_ctx:get()
      end)
      if ok_get and UEBridge.IsValidObject(pc_obj) then
        cr_pc = pc_obj
      end
    end
    if cr_pc ~= nil then
      shared.captured_local_pc = cr_pc
      object_cache["__LocalPlayerController"] = { obj = cr_pc, at = now_sec() }
    end

    local world_name = nil
    if cr_pc ~= nil then
      local ok_w, w = pcall(function()
        return cr_pc:GetWorld()
      end)
      if ok_w and UEBridge.IsValidObject(w) then
        world_name = UEBridge.GetFullNameSafe(w)
      end
    end

    -- Same world (e.g. entering/exiting vehicle or switching seats): skip heavy cache wipe & hook retry storm.
    if world_name ~= nil and world_name ~= "" and world_name ~= "<unknown>" and shared.last_world_name == world_name then
      authority_cache = nil
      return
    end

    if world_name ~= nil and world_name ~= "" and world_name ~= "<unknown>" then
      shared.last_world_name = world_name
    end
    UEBridge.InvalidateCache()
    if cr_pc ~= nil then
      object_cache["__LocalPlayerController"] = { obj = cr_pc, at = now_sec() }
    end
    reset_deferred_hook_attempts()
    if count_retryable_pending_hooks() > 0 then
      UEBridge.SafeExecuteWithDelay(1500, function()
        retry_deferred_hooks()
        ensure_deferred_retry_loop()
      end)
    end
  end)
  if ok_cr and pre_id ~= nil then
    shared.cache_hook = {
      path = path,
      pre_id = pre_id,
      post_id = post_id,
    }
  end
end

function UEBridge.init(cfg)
  UEBridge.Shutdown()
  global_cfg = cfg
  ensure_permanent_cache_invalidator()
end

function UEBridge.IsValidObject(obj)
  if obj == nil then
    return false
  end
  local ok, valid = pcall(function()
    return obj:IsValid()
  end)
  return ok and valid == true
end

function UEBridge.SafeCall(label, fn, ...)
  local ok, a, b, c = pcall(fn, ...)
  if not ok then
    ModLog.Once("err:" .. tostring(label), "WARN", string.format("%s failed: %s", tostring(label), tostring(a)))
    return false, nil
  end
  return true, a, b, c
end

function UEBridge.SafeGetProperty(obj, prop_name)
  if not UEBridge.IsValidObject(obj) then
    return nil, false
  end
  local ok, val = pcall(function()
    return obj[prop_name]
  end)
  if not ok then
    return nil, false
  end
  return val, true
end

function UEBridge.SafeSetProperty(obj, prop_name, value)
  if not UEBridge.IsValidObject(obj) then
    return false
  end
  local ok = pcall(function()
    obj[prop_name] = value
  end)
  return ok
end

-- In UE4SS v4.0.0 (Lua 5.4), every UFunction on a UObject is a userdata with __call.
-- Accept functions and callable userdata/tables, and reject invalid UFunction userdata.
function UEBridge.SafeInvoke(obj, method_name, ...)
  if not UEBridge.IsValidObject(obj) then
    return false, nil
  end
  local arg_count = select("#", ...)
  local args = { ... }
  local ok, result = pcall(function()
    local fn = obj[method_name]
    local fn_type = type(fn)
    local mt = getmetatable(fn)
    local is_callable = (fn_type == "function") or (type(mt) == "table" and mt.__call ~= nil)
    if not is_callable then
      error("method not callable: " .. tostring(method_name))
    end
    if fn_type == "userdata" then
      local ok_has_valid, is_valid_fn = pcall(function()
        return fn.IsValid
      end)
      if ok_has_valid and is_valid_fn ~= nil then
        local ok_valid, is_valid = pcall(function()
          return fn:IsValid()
        end)
        if ok_valid and is_valid == false then
          error("UFunction userdata invalid: " .. tostring(method_name))
        end
      end
    end
    return fn(obj, table.unpack(args, 1, arg_count))
  end)
  if not ok then
    ModLog.Debug(string.format("SafeInvoke(%s) unavailable: %s", tostring(method_name), tostring(result)))
    return false, nil, tostring(result)
  end
  return true, result, nil
end

-- Convert UE4SS FName / FString / FText userdata safely via :ToString().
function UEBridge.ToNameString(v)
  if v == nil then
    return ""
  end
  local t = type(v)
  if t == "string" then
    return v
  end
  if t == "number" or t == "boolean" then
    return tostring(v)
  end
  local ok_str, str = pcall(function()
    if v.ToString ~= nil then
      return v:ToString()
    end
    return nil
  end)
  if ok_str and type(str) == "string" then
    return str
  end
  return ""
end

-- Build a real UE4 FName for UFunctions expecting FName parameters (with safe fallback).
function UEBridge.MakeFName(str)
  if type(str) ~= "string" then
    return str
  end
  if FName ~= nil then
    local find_mode = (EFindName and EFindName.FNAME_Find) or 0
    local ok_find, fname = pcall(FName, str, find_mode)
    if ok_find and fname ~= nil then
      local check_str = UEBridge.ToNameString(fname)
      if check_str ~= "" and check_str ~= "None" then
        return fname
      end
    end
    local add_mode = (EFindName and EFindName.FNAME_Add) or 1
    local ok_add, added = pcall(FName, str, add_mode)
    if ok_add and added ~= nil then
      return added
    end
    local ok_plain, plain = pcall(FName, str)
    if ok_plain and plain ~= nil then
      return plain
    end
  end
  return str
end

function UEBridge.GetFullNameSafe(obj)
  if not UEBridge.IsValidObject(obj) then
    return "<invalid>"
  end
  local ok, name = pcall(function()
    return obj:GetFullName()
  end)
  return (ok and name) or "<unknown>"
end

-- Returns true only for live runtime UObjects/widgets, rejecting CDOs (Default__)
-- and UMG Blueprint archetype sub-widgets (<Class>_C:WidgetTree.<Child>).
function UEBridge.IsLiveRuntimeObject(obj)
  if not UEBridge.IsValidObject(obj) then
    return false
  end
  local full = UEBridge.GetFullNameSafe(obj)
  if full == "<invalid>" or full == "<unknown>" then
    return false
  end
  if full:find("Default__", 1, true) ~= nil then
    return false
  end
  if full:find("_C:WidgetTree.", 1, true) ~= nil then
    return false
  end
  return true
end

function UEBridge.GetKismetSystemLibrary()
  if UEHelpers and UEHelpers.GetKismetSystemLibrary then
    local ok, lib = pcall(UEHelpers.GetKismetSystemLibrary)
    if ok and UEBridge.IsValidObject(lib) then
      return lib
    end
  end
  local ok_s, lib_s = pcall(StaticFindObject, "/Script/Engine.Default__KismetSystemLibrary")
  if ok_s and UEBridge.IsValidObject(lib_s) then
    return lib_s
  end
  return nil
end

function UEBridge.GetKismetTextLibrary()
  if UEHelpers and UEHelpers.GetKismetTextLibrary then
    local ok, lib = pcall(UEHelpers.GetKismetTextLibrary)
    if ok and UEBridge.IsValidObject(lib) then
      return lib
    end
  end
  local ok_s, lib_s = pcall(StaticFindObject, "/Script/Engine.Default__KismetTextLibrary")
  if ok_s and UEBridge.IsValidObject(lib_s) then
    return lib_s
  end
  return nil
end

function UEBridge.MakeFText(str)
  local text_str = tostring(str or "")
  local ktl = UEBridge.GetKismetTextLibrary()
  if UEBridge.IsValidObject(ktl) then
    local ok, ftext = UEBridge.SafeInvoke(ktl, "Conv_StringToText", text_str)
    if ok and ftext ~= nil then
      return ftext
    end
  end
  if FText ~= nil then
    local ok_ctor, ftext_ctor = pcall(FText, text_str)
    if ok_ctor and ftext_ctor ~= nil then
      return ftext_ctor
    end
  end
  return nil
end

function UEBridge.FTextToString(ftext)
  if ftext == nil then
    return ""
  end
  if type(ftext) == "string" then
    return ftext
  end
  local ktl = UEBridge.GetKismetTextLibrary()
  if UEBridge.IsValidObject(ktl) then
    local ok, str = UEBridge.SafeInvoke(ktl, "Conv_TextToString", ftext)
    if ok and type(str) == "string" then
      return str
    end
  end
  return UEBridge.ToNameString(ftext)
end

function UEBridge.FindFirstCached(class_name)
  local ttl = 10.0
  if global_cfg and global_cfg.Performance and global_cfg.Performance.ObjectCacheTtlSec then
    ttl = global_cfg.Performance.ObjectCacheTtlSec
  end
  local t = now_sec()
  local entry = object_cache[class_name]
  if entry then
    if entry.miss then
      if (t - entry.at) < MISS_CACHE_TTL_SEC then
        return nil
      end
    elseif (t - entry.at) < ttl and UEBridge.IsValidObject(entry.obj) then
      return entry.obj
    end
  end

  local ok, found = pcall(FindFirstOf, class_name)
  if ok and UEBridge.IsLiveRuntimeObject(found) then
    object_cache[class_name] = { obj = found, at = t }
    return found
  end
  object_cache[class_name] = { obj = nil, miss = true, at = t }
  return nil
end

-- Resolves a live runtime UUserWidget without FindAllOf even when FindFirstOf hits a Blueprint
-- template (_C:WidgetTree.): checks cache -> FindFirstCached -> top-level GUILayer child property
-- -> UWidgetBlueprintLibrary:GetAllWidgetsOfClass fallback.
function UEBridge.FindLiveWidget(class_name, parent_layer_class, child_prop_name, class_path)
  local ttl = 10.0
  if global_cfg and global_cfg.Performance and global_cfg.Performance.ObjectCacheTtlSec then
    ttl = global_cfg.Performance.ObjectCacheTtlSec
  end
  local t = now_sec()
  local cache_key = "__LiveWidget:" .. tostring(class_name)
  local entry = object_cache[cache_key]
  if entry then
    if entry.miss then
      if (t - entry.at) < MISS_CACHE_TTL_SEC then
        return nil
      end
    elseif (t - entry.at) < ttl and UEBridge.IsLiveRuntimeObject(entry.obj) then
      return entry.obj
    end
  end

  local direct = UEBridge.FindFirstCached(class_name)
  if UEBridge.IsLiveRuntimeObject(direct) then
    object_cache[cache_key] = { obj = direct, at = t }
    return direct
  end

  if type(parent_layer_class) == "string" and type(child_prop_name) == "string" then
    local layer = UEBridge.FindFirstCached(parent_layer_class)
    if UEBridge.IsLiveRuntimeObject(layer) then
      local child = UEBridge.SafeGetProperty(layer, child_prop_name)
      if UEBridge.IsLiveRuntimeObject(child) then
        object_cache[cache_key] = { obj = child, at = t }
        return child
      end
    end
  end

  if type(class_path) == "string" and StaticFindObject ~= nil then
    local ok_lib, wbl = pcall(StaticFindObject, "/Script/UMG.Default__WidgetBlueprintLibrary")
    local ok_cls, wcls = pcall(StaticFindObject, class_path)
    local pc = UEBridge.GetLocalPlayerController()
    if ok_lib and UEBridge.IsValidObject(wbl) and ok_cls and UEBridge.IsValidObject(wcls) and UEBridge.IsValidObject(pc) then
      local out_widgets = {}
      local ok_call = UEBridge.SafeInvoke(wbl, "GetAllWidgetsOfClass", pc, out_widgets, wcls, false)
      if ok_call and type(out_widgets) == "table" then
        for i = 1, #out_widgets do
          if UEBridge.IsLiveRuntimeObject(out_widgets[i]) then
            object_cache[cache_key] = { obj = out_widgets[i], at = t }
            return out_widgets[i]
          end
        end
      end
    end
  end

  object_cache[cache_key] = { obj = nil, miss = true, at = t }
  return nil
end

function UEBridge.InvalidateCache(class_name)
  if class_name then
    object_cache[class_name] = nil
  else
    object_cache = {}
    authority_cache = nil
  end
end

-- Fail-closed check: confirms this PlayerController belongs to the local player (Solo, Host, or Guest).
local function is_local_controller(pc)
  if not UEBridge.IsValidObject(pc) then
    return false
  end
  if UEBridge.IsValidObject(shared.captured_local_pc) and pc == shared.captured_local_pc then
    return true
  end
  local ok_lp, is_lp = UEBridge.SafeInvoke(pc, "IsLocalPlayerController")
  if ok_lp and type(is_lp) == "boolean" then
    return is_lp
  end
  local ok_lc, is_lc = UEBridge.SafeInvoke(pc, "IsLocalController")
  if ok_lc and type(is_lc) == "boolean" then
    return is_lc
  end
  -- In UE4, only a local PlayerController owns a ULocalPlayer in pc.Player (remote Coop clients have NetConnection).
  local player_obj = UEBridge.SafeGetProperty(pc, "Player")
  if UEBridge.IsValidObject(player_obj) then
    local player_name = UEBridge.GetFullNameSafe(player_obj)
    if player_name:find("LocalPlayer", 1, true) ~= nil then
      return true
    end
  end
  return false
end

local function resolve_pc_from_game_instance()
  local gi = nil
  if UEHelpers and UEHelpers.GetGameInstance then
    local ok_gi, found_gi = pcall(UEHelpers.GetGameInstance)
    if ok_gi and UEBridge.IsValidObject(found_gi) then
      gi = found_gi
    end
  end
  if not UEBridge.IsValidObject(gi) then
    gi = UEBridge.FindFirstCached("GameInstance")
  end
  if not UEBridge.IsValidObject(gi) then
    return nil
  end
  local ok_pc, pc = pcall(function()
    local lps = gi.LocalPlayers
    if lps == nil then
      return nil
    end
    local lp = lps[1]
    if lp ~= nil then
      return lp.PlayerController
    end
    return nil
  end)
  if ok_pc and UEBridge.IsValidObject(pc) then
    return pc
  end
  return nil
end

-- Priority resolution: ClientRestart capture -> GameInstance.LocalPlayers[1].PlayerController -> cached fallback.
-- Zero FindAllOf scans; negative-cached briefly on miss to prevent per-tick storms during menu/loading transitions.
function UEBridge.GetLocalPlayerController()
  local ttl = 10.0
  if global_cfg and global_cfg.Performance and global_cfg.Performance.ObjectCacheTtlSec then
    ttl = global_cfg.Performance.ObjectCacheTtlSec
  end
  local t = now_sec()
  local entry = object_cache["__LocalPlayerController"]
  if entry then
    if entry.miss then
      if (t - entry.at) < 1.0 then
        return nil
      end
    elseif (t - entry.at) < ttl and UEBridge.IsValidObject(entry.obj) then
      return entry.obj
    end
  end

  if UEBridge.IsValidObject(shared.captured_local_pc) then
    object_cache["__LocalPlayerController"] = { obj = shared.captured_local_pc, at = t }
    return shared.captured_local_pc
  end

  local gi_pc = resolve_pc_from_game_instance()
  if UEBridge.IsValidObject(gi_pc) then
    local ok_lp, is_lp = UEBridge.SafeInvoke(gi_pc, "IsLocalPlayerController")
    if not ok_lp or is_lp ~= false then
      object_cache["__LocalPlayerController"] = { obj = gi_pc, at = t }
      return gi_pc
    end
  end

  for _, cls in ipairs({ "BP_PlayerController_C", "PsPlayerController", "PlayerController" }) do
    local pc = UEBridge.FindFirstCached(cls)
    if UEBridge.IsValidObject(pc) and is_local_controller(pc) then
      object_cache["__LocalPlayerController"] = { obj = pc, at = t }
      return pc
    end
  end
  object_cache["__LocalPlayerController"] = { obj = nil, miss = true, at = t }
  return nil
end

local function get_local_world()
  local pc = UEBridge.GetLocalPlayerController()
  if UEBridge.IsValidObject(pc) then
    local ok_direct, direct_world = pcall(function()
      return pc:GetWorld()
    end)
    if ok_direct and UEBridge.IsValidObject(direct_world) then
      return direct_world
    end
    local ok_w, world = UEBridge.SafeInvoke(pc, "GetWorld")
    if ok_w and UEBridge.IsValidObject(world) then
      return world
    end
  end
  return nil
end

-- Fail-closed check: only returns true when UE4 confirms this Pawn is locally controlled.
local function is_locally_controlled_pawn(pawn)
  if not UEBridge.IsValidObject(pawn) then
    return false
  end
  local ok_loc, is_loc = UEBridge.SafeInvoke(pawn, "IsLocallyControlled")
  if ok_loc and type(is_loc) == "boolean" then
    return is_loc
  end
  local ctrl = UEBridge.SafeGetProperty(pawn, "Controller")
  if UEBridge.IsValidObject(ctrl) and is_local_controller(ctrl) then
    return true
  end
  return false
end

function UEBridge.GetLocalPlayerCharacter()
  local pc = UEBridge.GetLocalPlayerController()
  if UEBridge.IsValidObject(pc) then
    local ok, pawn = UEBridge.SafeInvoke(pc, "K2_GetPawn")
    if ok and UEBridge.IsValidObject(pawn) then
      return pawn
    end
    local prop_pawn = UEBridge.SafeGetProperty(pc, "Pawn")
    if UEBridge.IsValidObject(prop_pawn) then
      return prop_pawn
    end
  end
  for _, cls in ipairs({ "BP_PlayerCharacter_C", "PsPlayerCharacter" }) do
    local ch = UEBridge.FindFirstCached(cls)
    if UEBridge.IsValidObject(ch) and is_locally_controlled_pawn(ch) then
      return ch
    end
  end
  return nil
end

function UEBridge.GetGameState()
  local world = get_local_world()
  if UEBridge.IsValidObject(world) then
    local gs_w = UEBridge.SafeGetProperty(world, "GameState")
    if UEBridge.IsValidObject(gs_w) then
      return gs_w
    end
  end
  local gs = UEBridge.FindFirstCached("BP_GameState_C")
  if UEBridge.IsValidObject(gs) then
    return gs
  end
  local ps_gs = UEBridge.FindFirstCached("PsGameStateBase")
  if UEBridge.IsValidObject(ps_gs) then
    return ps_gs
  end
  return UEBridge.FindFirstCached("GameStateBase")
end

-- Determine network authority exclusively via AGameModeBase or AGameStateBase (cached for 2s; zero per-call FindAllOf).
-- Fail-closed when uncertain.
function UEBridge.GetNetworkAuthority()
  local now = now_sec()
  if authority_cache ~= nil and (now - authority_cache.at) < AUTHORITY_CACHE_TTL_SEC then
    return authority_cache.role, authority_cache.has_auth, authority_cache.is_coop
  end

  local has_auth = nil

  local world = get_local_world()
  if UEBridge.IsValidObject(world) then
    local gm_w = UEBridge.SafeGetProperty(world, "AuthorityGameMode")
    if UEBridge.IsValidObject(gm_w) then
      has_auth = true
    end
  end

  local gs = UEBridge.GetGameState()
  if has_auth == nil and UEBridge.IsValidObject(gs) then
    local ok_auth, res_auth = UEBridge.SafeInvoke(gs, "HasAuthority")
    if ok_auth and type(res_auth) == "boolean" then
      has_auth = res_auth
    else
      local role_val, ok_role = UEBridge.SafeGetProperty(gs, "Role")
      if ok_role and type(role_val) == "number" then
        -- UE4 ENetRole::ROLE_Authority == 3
        has_auth = (role_val == 3)
      end
    end
  end

  -- Last-resort fallback only when neither world nor GameState is available yet (never runs during active Coop Guest play).
  if has_auth == nil and not UEBridge.IsValidObject(gs) and UEHelpers and UEHelpers.GetGameModeBase then
    local ok_gm, gm = pcall(UEHelpers.GetGameModeBase)
    if ok_gm and UEBridge.IsValidObject(gm) then
      has_auth = true
    end
  end

  if has_auth == nil then
    authority_cache = { role = "Unknown", has_auth = false, is_coop = false, at = now - (AUTHORITY_CACHE_TTL_SEC * 0.5) }
    return "Unknown", false, false
  end

  local player_count = 1
  if UEBridge.IsValidObject(gs) then
    local pa, ok_pa = UEBridge.SafeGetProperty(gs, "PlayerArray")
    if ok_pa and pa ~= nil then
      local ok_len, len = pcall(function()
        return pa:GetArrayNum()
      end)
      if ok_len and type(len) == "number" and len > 0 then
        player_count = len
      end
    end
  end

  local is_coop = (player_count > 1) or (not has_auth)
  local role = "Solo"
  if is_coop then
    role = has_auth and "Host" or "Guest"
  end

  authority_cache = {
    role = role,
    has_auth = has_auth,
    is_coop = is_coop,
    at = now,
  }

  if global_cfg and global_cfg.Multiplayer and global_cfg.Multiplayer.LogAuthorityDecisions then
    ModLog.Changed(
      "network_role",
      role,
      "INFO",
      string.format("Network authority detected: %s (players=%d, hasAuthority=%s).", role, player_count, tostring(has_auth))
    )
  end

  return role, has_auth, is_coop
end

function UEBridge.CanRunModule(scope, cfg)
  local role, has_auth, is_coop = UEBridge.GetNetworkAuthority()
  local mp = (cfg and cfg.Multiplayer) or {}

  if scope == "ClientSafe" then
    if is_coop and mp.EnableClientModulesInCoop == false then
      return false, role, "client_modules_disabled_in_coop"
    end
    return true, role, "allowed"
  end

  -- HostAuthoritative: unlocked for Coop Guests too when BothPlayersHaveMod = true (default).
  if is_coop and mp.EnableHostModulesInCoop == false then
    return false, role, "host_modules_disabled_in_coop"
  end
  if has_auth == true then
    return true, role, "allowed"
  end
  if role == "Guest" and mp.BothPlayersHaveMod ~= false then
    return true, role, "allowed_coop_peer_mod"
  end
  return false, role, (role == "Unknown") and "authority_unknown_fail_closed" or "guest_not_host"
end

-- Pure UE4 authority check for server-owned mutations that must never execute locally on a Coop Guest
-- (e.g. ConductPoints writes, EncounterReport joins, DestroyActor, escorted NPC movement speed).
function UEBridge.HasServerAuthority()
  local _, has_auth = UEBridge.GetNetworkAuthority()
  return has_auth == true
end

-- Resolves BP_MenuControllerComponent_C using verified C++ and Blueprint accessors.
function UEBridge.GetMenuController(pc)
  local target_pc = UEBridge.IsValidObject(pc) and pc or UEBridge.GetLocalPlayerController()
  if not UEBridge.IsValidObject(target_pc) then
    return nil
  end
  local ok_cpp, comp_cpp = UEBridge.SafeInvoke(target_pc, "GetMenuControllerComponent")
  if ok_cpp and UEBridge.IsValidObject(comp_cpp) then
    return comp_cpp
  end
  local ok_bp, comp_bp = UEBridge.SafeInvoke(target_pc, "GetMenuController")
  if ok_bp and UEBridge.IsValidObject(comp_bp) then
    return comp_bp
  end
  local prop_mc = UEBridge.SafeGetProperty(target_pc, "MenuControllerComponent")
  if UEBridge.IsValidObject(prop_mc) then
    return prop_mc
  end
  return nil
end

-- Checks verified BP_MenuControllerComponent_C flags and active popup/report layers.
-- Returns: is_open (boolean), known (boolean), reason (string).
function UEBridge.IsGameMenuOpen(pc)
  local mc = UEBridge.GetMenuController(pc)
  local known = false

  if UEBridge.IsValidObject(mc) then
    local ok_ss, shift_sel = UEBridge.SafeInvoke(mc, "IsShiftSelectionCurrentlyShown")
    if ok_ss and type(shift_sel) == "boolean" then
      known = true
      if shift_sel == true then
        return true, true, "shift_selection_open"
      end
    end
    local ok_sm, showing_menu = UEBridge.SafeInvoke(mc, "IsShowingMenu")
    if ok_sm and type(showing_menu) == "boolean" then
      known = true
      if showing_menu == true then
        return true, true, "menu_open"
      end
    end
    for _, flag in ipairs({ "bIsShowingMenu", "bIsShowingMultiplayerOverview", "bIsShowingNotificationPopup" }) do
      local val, ok_f = UEBridge.SafeGetProperty(mc, flag)
      if ok_f and type(val) == "boolean" then
        known = true
        if val == true then
          return true, true, flag
        end
      end
    end
  end

  local layer_checks = {
    { "WBP_AssignmentPopupLayer_C", "/Game/Core/Game/GUI/Computer/MapApp/WBP_AssignmentPopupLayer.WBP_AssignmentPopupLayer_C", "assignment_popup_open" },
    { "WBP_WritingReports_App_C", "/Game/Core/Game/GUI/Computer/WritingReports/WBP_WritingReports_App.WBP_WritingReports_App_C", "writing_reports_open" },
    { "WBP_ShiftEndReport_C", "/Game/Core/Game/GUI/Computer/WritingReports/ShiftReport/WBP_ShiftEndReport.WBP_ShiftEndReport_C", "shift_end_report_open" },
  }
  for _, spec in ipairs(layer_checks) do
    local w = UEBridge.FindFirstCached(spec[1])
    if UEBridge.IsLiveRuntimeObject(w) then
      local active, ok_a = UEBridge.SafeGetProperty(w, "bIsWidgetActive")
      if ok_a and active == true then
        return true, true, spec[3]
      end
    end
  end

  if known then
    return false, true, "no_menu_detected"
  end
  return true, false, "menu_state_unknown_fail_closed"
end

-- Central fail-closed arbiter before hiding mouse cursor or forcing DIM_GameOnly / EnableInput.
function UEBridge.CanTouchInputMode(allow_when_menu_unknown, pc)
  local menu_open, known, reason = UEBridge.IsGameMenuOpen(pc)
  if menu_open and known then
    return false, reason
  end
  if not known and allow_when_menu_unknown ~= true then
    return false, reason
  end
  return true, reason
end

-- UE4SS v4.0.0 Delayed Actions API (100% GameThread, never touches lua_State from background threads).
function UEBridge.SafeExecuteWithDelay(delay_ms, fn)
  if type(fn) ~= "function" then
    return false
  end
  if ExecuteInGameThreadWithDelay == nil then
    ModLog.Once("exec_delay_missing", "WARN", "ExecuteInGameThreadWithDelay is unavailable in this UE4SS build.")
    return false
  end
  local gen = shared.generation
  local ms = math.max(0, math.floor(tonumber(delay_ms) or 0))
  local ok, handle_or_err = pcall(ExecuteInGameThreadWithDelay, ms, function()
    if shared.generation ~= gen then
      return
    end
    pcall(fn)
  end)
  if not ok then
    ModLog.Once("exec_delay_err", "WARN", "ExecuteInGameThreadWithDelay failed: " .. tostring(handle_or_err))
    return false
  end
  return true
end

local function remove_scheduled_loop(loop_id)
  for i = #shared.scheduled_loops, 1, -1 do
    if shared.scheduled_loops[i].id == loop_id then
      table.remove(shared.scheduled_loops, i)
    end
  end
end

local function ensure_scheduler_running()
  if shared.scheduler_handle ~= nil or #shared.scheduled_loops == 0 then
    return shared.scheduler_handle ~= nil
  end
  if LoopInGameThreadWithDelay == nil then
    ModLog.Once("loop_gt_missing", "WARN", "LoopInGameThreadWithDelay is unavailable in this UE4SS build.")
    return false
  end
  local gen = shared.generation
  local tick_ms = math.floor(SCHEDULER_TICK_MS)
  local ok, handle_or_err = pcall(LoopInGameThreadWithDelay, tick_ms, function()
    if shared.generation ~= gen then
      cancel_scheduler_handle()
      return true
    end
    if #shared.scheduled_loops == 0 then
      cancel_scheduler_handle()
      return true
    end

    local now = now_sec()
    local snapshot = {}
    for i = 1, #shared.scheduled_loops do
      snapshot[i] = shared.scheduled_loops[i]
    end

    for i = 1, #snapshot do
      local task = snapshot[i]
      if task ~= nil then
        if task.should_stop ~= nil and task.should_stop() then
          remove_scheduled_loop(task.id)
        elseif now >= task.next_run then
          task.next_run = now + task.interval_sec
          UEBridge.SafeCall(task.id, task.fn)
          if task.should_stop ~= nil and task.should_stop() then
            remove_scheduled_loop(task.id)
          end
        end
      end
    end

    if #shared.scheduled_loops == 0 then
      cancel_scheduler_handle()
      return true
    end
    return false
  end)
  if ok and handle_or_err ~= nil then
    shared.scheduler_handle = handle_or_err
    return true
  end
  ModLog.Once("loop_gt_err", "WARN", "LoopInGameThreadWithDelay failed: " .. tostring(handle_or_err))
  return false
end

function UEBridge.StartLoop(loop_id, interval_ms, callback, should_stop)
  if type(loop_id) ~= "string" or type(callback) ~= "function" then
    return false
  end
  local ms = math.max(50, math.floor(tonumber(interval_ms) or 500))
  local interval_sec = ms / 1000.0
  remove_scheduled_loop(loop_id)
  shared.scheduled_loops[#shared.scheduled_loops + 1] = {
    id = loop_id,
    interval_sec = interval_sec,
    next_run = now_sec() + interval_sec,
    fn = callback,
    should_stop = should_stop,
  }
  return ensure_scheduler_running()
end

-- Deduplicated NotifyOnNewObject across HotReloads (one native listener per class_path).
function UEBridge.SafeNotifyOnNewObject(class_path, callback)
  if NotifyOnNewObject == nil or type(class_path) ~= "string" or type(callback) ~= "function" then
    return false
  end
  local listeners = shared.new_object_listeners[class_path]
  if not listeners then
    listeners = {}
    shared.new_object_listeners[class_path] = listeners
  end
  listeners[#listeners + 1] = callback

  if shared.new_object_hooks[class_path] then
    return true
  end

  local ok, err = pcall(NotifyOnNewObject, class_path, function(new_obj)
    if not UEBridge.IsLiveRuntimeObject(new_obj) then
      return
    end
    local active_list = shared.new_object_listeners[class_path]
    if not active_list then
      return
    end
    for _, cb in ipairs(active_list) do
      pcall(cb, new_obj)
    end
  end)
  if ok then
    shared.new_object_hooks[class_path] = true
  else
    ModLog.Debug(string.format("NotifyOnNewObject(%s) unavailable: %s", tostring(class_path), tostring(err)))
  end
  return ok
end

local function make_guarded_callback(gen, hook_id, candidate, phase, fn)
  return function(...)
    if shared.generation ~= gen then
      return
    end
    local cb_ok, err = pcall(fn, ...)
    if not cb_ok then
      ModLog.Once(
        "hook_cb_err:" .. hook_id .. ":" .. phase,
        "ERROR",
        string.format("Hook '%s' (%s, %s) callback error: %s", hook_id, candidate, phase, tostring(err))
      )
    end
  end
end

local function try_register_candidates(entry)
  if shared.active_hooks[entry.hook_id] then
    return true
  end
  if RegisterHook == nil then
    return false
  end
  local gen = shared.generation
  for _, candidate in ipairs(entry.candidates) do
    local ok, pre_id, post_id
    if entry.post_cb ~= nil then
      local pre_wrapper = entry.pre_cb and make_guarded_callback(gen, entry.hook_id, candidate, "pre", entry.pre_cb) or function() end
      local post_wrapper = make_guarded_callback(gen, entry.hook_id, candidate, "post", entry.post_cb)
      ok, pre_id, post_id = pcall(RegisterHook, candidate, pre_wrapper, post_wrapper)
    else
      local pre_wrapper = make_guarded_callback(gen, entry.hook_id, candidate, "pre", entry.pre_cb)
      ok, pre_id, post_id = pcall(RegisterHook, candidate, pre_wrapper)
    end
    if ok and pre_id ~= nil then
      shared.active_hooks[entry.hook_id] = { path = candidate, pre_id = pre_id, post_id = post_id }
      ModLog.Once(
        "hook_ok:" .. entry.hook_id,
        "INFO",
        string.format("Hook attached [%s] -> %s (%s)", entry.hook_id, candidate, entry.post_cb and "post" or "pre")
      )
      return true
    end
  end
  return false
end

-- Budgeted retry: attaches up to MAX_ATTACHES_PER_RETRY_TICK already-loaded hooks (~0.08ms each)
-- while capping slow misses to MAX_MISSES_PER_RETRY_TICK per tick and MAX_DEFERRED_ATTEMPTS_PER_WORLD
-- per world load (reset only on actual world change), eliminating both 2-minute attach delays and hitches.
retry_deferred_hooks = function()
  local total = #deferred_hooks
  if total == 0 then
    return
  end
  if deferred_retry_cursor < 1 or deferred_retry_cursor > total then
    deferred_retry_cursor = 1
  end
  local checked = 0
  local attached_count = 0
  local miss_count = 0
  while checked < total and attached_count < MAX_ATTACHES_PER_RETRY_TICK and miss_count < MAX_MISSES_PER_RETRY_TICK do
    local entry = deferred_hooks[deferred_retry_cursor]
    deferred_retry_cursor = (deferred_retry_cursor % total) + 1
    checked = checked + 1
    if entry and not shared.active_hooks[entry.hook_id] and (entry.attempts or 0) < MAX_DEFERRED_ATTEMPTS_PER_WORLD then
      entry.attempts = (entry.attempts or 0) + 1
      if try_register_candidates(entry) then
        attached_count = attached_count + 1
      else
        miss_count = miss_count + 1
      end
    end
  end
end

-- Lightweight 5-second GameThread retry task for dynamically loaded patrol Blueprints;
-- unschedules itself automatically once all pending hooks either attach or finish their bounded per-world retries.
ensure_deferred_retry_loop = function()
  if count_retryable_pending_hooks() == 0 then
    return
  end
  for i = 1, #shared.scheduled_loops do
    if shared.scheduled_loops[i].id == "UEBridge.DeferredHooks" then
      ensure_scheduler_running()
      return
    end
  end
  UEBridge.StartLoop(
    "UEBridge.DeferredHooks",
    math.floor(5000),
    retry_deferred_hooks,
    function()
      return count_retryable_pending_hooks() == 0
    end
  )
end

-- Tries alias candidates of ONE target UFunction in order; supports native UE4SS v4.0.0 PostCallback (3rd param).
-- Use a distinct hook_id for each distinct class/function.
function UEBridge.SafeRegisterHook(hook_id, candidates, pre_cb, post_cb)
  if pre_cb == nil and post_cb == nil then
    return false
  end
  local entry = {
    hook_id = hook_id,
    candidates = candidates,
    pre_cb = pre_cb,
    post_cb = post_cb,
    attempts = 0,
  }
  if try_register_candidates(entry) then
    return true
  end
  deferred_hooks[#deferred_hooks + 1] = entry
  ensure_permanent_cache_invalidator()
  ensure_deferred_retry_loop()
  ModLog.Once(
    "hook_defer:" .. hook_id,
    "DEBUG",
    string.format("Hook [%s] deferred until Blueprint class loads (first candidate: %s).", hook_id, tostring(candidates[1]))
  )
  return false
end

function UEBridge.GetHookReport()
  local attached = {}
  local pending = {}
  for id, info in pairs(shared.active_hooks) do
    attached[#attached + 1] = id .. "=" .. tostring(info.path)
  end
  for _, entry in ipairs(deferred_hooks) do
    if not shared.active_hooks[entry.hook_id] then
      pending[#pending + 1] = entry.hook_id
    end
  end
  table.sort(attached)
  table.sort(pending)
  return attached, pending
end

local NATIVE_UNSTUCK_HOOKS = {
  "/Game/Core/Application/GUI/MainMenu/Panels/WBP_MainMenu.WBP_MainMenu_C:UnstuckPlayer",
  "Function /Game/Core/Application/GUI/MainMenu/Panels/WBP_MainMenu.WBP_MainMenu_C:UnstuckPlayer",
}

local function dispatch_native_unstuck_handlers()
  local handlers = shared.native_unstuck_handlers
  if type(handlers) ~= "table" then
    return
  end
  for i = 1, #handlers do
    local item = handlers[i]
    if item and type(item.fn) == "function" then
      UEBridge.SafeCall("native_unstuck:" .. tostring(item.id), item.fn)
    end
  end
end

-- Native integration hook: attaches modules to the game's built-in Pause Menu "Unstuck" button
-- (WBP_MainMenu_C:UnstuckPlayer) instead of registering custom keyboard shortcuts.
function UEBridge.RegisterNativeUnstuckHandler(handler_id, callback)
  if type(handler_id) ~= "string" or type(callback) ~= "function" then
    return false
  end
  for i = #shared.native_unstuck_handlers, 1, -1 do
    if shared.native_unstuck_handlers[i].id == handler_id then
      table.remove(shared.native_unstuck_handlers, i)
    end
  end
  shared.native_unstuck_handlers[#shared.native_unstuck_handlers + 1] = {
    id = handler_id,
    fn = callback,
  }
  if not shared.active_hooks["UEBridge.NativeUnstuckPlayer"] then
    local already_deferred = false
    for _, entry in ipairs(deferred_hooks) do
      if entry.hook_id == "UEBridge.NativeUnstuckPlayer" then
        already_deferred = true
        break
      end
    end
    if not already_deferred then
      UEBridge.SafeRegisterHook("UEBridge.NativeUnstuckPlayer", NATIVE_UNSTUCK_HOOKS, nil, function()
        ModLog.Info("Native Pause Menu UnstuckPlayer triggered; running integrated recovery handlers.")
        UEBridge.SafeExecuteWithDelay(math.floor(150), dispatch_native_unstuck_handlers)
      end)
    end
  end
  return true
end

return UEBridge
