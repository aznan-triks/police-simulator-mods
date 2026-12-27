-- QOL-11: Responsive "Skip / Passer" Fix for Dialogues & Shift End Report (ClientSafe).
-- Native integration (zero custom keybinds):
--   1. Captures live FDialoguePlaybackStateHandle values directly from DialoguePlaybackComponent:StartDialogueLineTimer,
--      BP_DialogueManager_C.CurrentlyPlayingDialogueVOs (TMap), WBP_DialogueSubtitles_C:DisplayDialogueLine,
--      and WBP_InteractionPrompt_SkipDialogueLine_C.CurrentPlayingDialogueStateHandle.
--   2. Tunes DialoguePlaybackComponent (MinDialogueLineDuration, PauseBetweenDialogueLines, TimePerCharacter).
--   3. Hooks HandleTrySkippingDialogueLine & HandleDialogueLineSkipRequested: stops active AudioComponents
--      directly, invokes CheatManager:Ps_SkipCurrentDialogue, Server_SkipDialogueLine(h),
--      HandleDialogueLineFinished(h), Authority_HandleDialoguePlaybackFinished(h), and fast-forwards
--      active AnimMontages (20x, restored to 1.0x after 350ms) on Player, Speaker, Recipient, and target NPC.
--   4. Automatically fast-forwards slow WBP_ShiftEndReport_C animations after Coop stats populate.
-- Zero FindAllOf scans, zero ReceiveTick hooks.
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local DialogueSkipFix = {}

local mod_cfg = nil
local state = PatrolRules.create_dialogue_skip_state()
local cached_dialogue_mgr = nil
local cached_playback_comp = nil
local cached_skip_prompt = nil
local cached_shift_report = nil
local in_skip_execution = false

-- Ring buffer of recently started dialogue state handles captured directly from DialoguePlaybackComponent.
local recent_dialogue_handles = {}
local MAX_RECENT_HANDLES = 8
local HANDLE_TTL_SEC = 45.0

local SKIP_MONTAGE_PLAY_RATE = 20.0

local DIALOGUE_MANAGER_CLASS = "/Game/Core/Game/BP_DialogueManager.BP_DialogueManager_C"
local SKIP_PROMPT_CLASS = "/Game/Core/Game/GUI/Dialogue/WBP_InteractionPrompt_SkipDialogueLine.WBP_InteractionPrompt_SkipDialogueLine_C"
local SHIFT_REPORT_CLASS = "/Game/Core/Game/GUI/Computer/WritingReports/ShiftReport/WBP_ShiftEndReport.WBP_ShiftEndReport_C"

local TRY_SKIP_CHAR_HOOKS = {
  "/Script/Boston.PsPlayerCharacter:HandleTrySkippingDialogueLine",
  "Function /Script/Boston.PsPlayerCharacter:HandleTrySkippingDialogueLine",
}

local DIALOGUE_SKIP_REQ_HOOKS = {
  "/Script/Boston.PsDialogueManager:HandleDialogueLineSkipRequested",
  "Function /Script/Boston.PsDialogueManager:HandleDialogueLineSkipRequested",
  "/Game/Core/Game/BP_DialogueManager.BP_DialogueManager_C:HandleDialogueLineSkipRequested",
}

local START_LINE_TIMER_HOOKS = {
  "/Script/AesirDialogueSystem.DialoguePlaybackComponent:StartDialogueLineTimer",
  "Function /Script/AesirDialogueSystem.DialoguePlaybackComponent:StartDialogueLineTimer",
}

local SUBTITLE_DISPLAY_HOOKS = {
  "/Game/Core/Game/GUI/Dialogue/WBP_DialogueSubtitles.WBP_DialogueSubtitles_C:DisplayDialogueLine",
  "Function /Game/Core/Game/GUI/Dialogue/WBP_DialogueSubtitles.WBP_DialogueSubtitles_C:DisplayDialogueLine",
}

local DIALOGUE_MGR_BEGIN_HOOKS = {
  "/Game/Core/Game/BP_DialogueManager.BP_DialogueManager_C:ReceiveBeginPlay",
  "Function /Game/Core/Game/BP_DialogueManager.BP_DialogueManager_C:ReceiveBeginPlay",
}

local SKIP_PROMPT_SHOW_HOOKS = {
  "/Game/Core/Game/GUI/Dialogue/WBP_InteractionPrompt_SkipDialogueLine.WBP_InteractionPrompt_SkipDialogueLine_C:ShowSkipButton",
  "Function /Game/Core/Game/GUI/Dialogue/WBP_InteractionPrompt_SkipDialogueLine.WBP_InteractionPrompt_SkipDialogueLine_C:ShowSkipButton",
}

local SKIP_PROMPT_INIT_HOOKS = {
  "/Game/Core/Game/GUI/Dialogue/WBP_InteractionPrompt_SkipDialogueLine.WBP_InteractionPrompt_SkipDialogueLine_C:OnInitialized",
  "Function /Game/Core/Game/GUI/Dialogue/WBP_InteractionPrompt_SkipDialogueLine.WBP_InteractionPrompt_SkipDialogueLine_C:OnInitialized",
}

local SHIFT_REPORT_ACTIVATE_HOOKS = {
  "/Game/Core/Game/GUI/Computer/WritingReports/ShiftReport/WBP_ShiftEndReport.WBP_ShiftEndReport_C:HandleActivateWidget",
  "Function /Game/Core/Game/GUI/Computer/WritingReports/ShiftReport/WBP_ShiftEndReport.WBP_ShiftEndReport_C:HandleActivateWidget",
}

local function remember_dialogue_handle(handle)
  if handle == nil then
    return
  end
  local now = UEBridge.now_sec()
  -- Prune expired entries first
  local kept = {}
  for i = 1, #recent_dialogue_handles do
    local entry = recent_dialogue_handles[i]
    if entry and (now - entry.at) <= HANDLE_TTL_SEC then
      kept[#kept + 1] = entry
    end
  end
  kept[#kept + 1] = { handle = handle, at = now }
  while #kept > MAX_RECENT_HANDLES do
    table.remove(kept, 1)
  end
  recent_dialogue_handles = kept
end

local function resolve_dialogue_manager()
  if UEBridge.IsValidObject(cached_dialogue_mgr) then
    return cached_dialogue_mgr
  end
  local found = UEBridge.FindFirstCached("BP_DialogueManager_C")
  if UEBridge.IsValidObject(found) then
    cached_dialogue_mgr = found
    return found
  end
  return nil
end

local function resolve_playback_component(mgr)
  if UEBridge.IsValidObject(cached_playback_comp) then
    return cached_playback_comp
  end
  local target_mgr = UEBridge.IsValidObject(mgr) and mgr or resolve_dialogue_manager()
  if not UEBridge.IsValidObject(target_mgr) then
    return nil
  end
  local ok_fn, comp = UEBridge.SafeInvoke(target_mgr, "GetPlaybackComponent")
  if ok_fn and UEBridge.IsValidObject(comp) then
    cached_playback_comp = comp
    return comp
  end
  local prop_comp = UEBridge.SafeGetProperty(target_mgr, "PlaybackComponent")
  if UEBridge.IsValidObject(prop_comp) then
    cached_playback_comp = prop_comp
    return prop_comp
  end
  local alt_comp = UEBridge.SafeGetProperty(target_mgr, "DialoguePlaybackComponent")
  if UEBridge.IsValidObject(alt_comp) then
    cached_playback_comp = alt_comp
    return alt_comp
  end
  return nil
end

local function tune_dialogue_manager(mgr, explicit_playback)
  if not mod_cfg or not mod_cfg.DialogueSkipFix.Enabled then
    return
  end
  local target = UEBridge.IsValidObject(mgr) and mgr or resolve_dialogue_manager()
  local playback = UEBridge.IsValidObject(explicit_playback) and explicit_playback or resolve_playback_component(target)
  if UEBridge.IsValidObject(target) then
    cached_dialogue_mgr = target
  end
  if UEBridge.IsValidObject(playback) then
    cached_playback_comp = playback
  end
  local sec = mod_cfg.DialogueSkipFix
  local tuned = false

  if UEBridge.IsValidObject(playback) then
    tuned = UEBridge.SafeSetProperty(playback, "MinDialogueLineDuration", sec.MinLineDurationSec) or tuned
    tuned = UEBridge.SafeSetProperty(playback, "PauseBetweenDialogueLines", sec.PauseBetweenLinesSec) or tuned
    tuned = UEBridge.SafeSetProperty(playback, "TimePerCharacter", 0.005) or tuned
  end
  if UEBridge.IsValidObject(target) then
    tuned = UEBridge.SafeSetProperty(target, "MinDialogueLineDuration", sec.MinLineDurationSec) or tuned
    tuned = UEBridge.SafeSetProperty(target, "PauseBetweenDialogueLines", sec.PauseBetweenLinesSec) or tuned
  end

  if tuned then
    ModLog.Once(
      "qol11_tuned_mgr",
      "INFO",
      string.format(
        "DialogueSkipFix tuned PlaybackComponent (MinDialogueLineDuration=%.2fs, PauseBetweenDialogueLines=%.2fs).",
        sec.MinLineDurationSec,
        sec.PauseBetweenLinesSec
      )
    )
  end
end

local function add_unique_handle(list, h)
  if h == nil then
    return
  end
  for i = 1, #list do
    if list[i] == h then
      return
    end
  end
  list[#list + 1] = h
end

-- Collects live handles from BP_DialogueManager_C.CurrentlyPlayingDialogueVOs (TMap),
-- our direct StartDialogueLineTimer capture cache, and WBP_InteractionPrompt_SkipDialogueLine_C.
-- Also stops active UAudioComponent values directly when stop_audio == true.
local function read_active_dialogue_handles_and_stop_vos(mgr, stop_audio)
  local handles = {}
  local stopped_audio_count = 0

  -- Source 1: BP_DialogueManager_C.CurrentlyPlayingDialogueVOs (TMap<FDialoguePlaybackStateHandle, UAudioComponent*>)
  local target_mgr = UEBridge.IsValidObject(mgr) and mgr or resolve_dialogue_manager()
  if UEBridge.IsValidObject(target_mgr) then
    local vo_map, ok_map = UEBridge.SafeGetProperty(target_mgr, "CurrentlyPlayingDialogueVOs")
    if ok_map and vo_map ~= nil then
      pcall(function()
        if vo_map.ForEach ~= nil then
          vo_map:ForEach(function(k_ref, v_ref)
            local key_val = k_ref
            if type(k_ref) == "userdata" and k_ref.get ~= nil then
              local ok_k, unwrapped_k = pcall(function() return k_ref:get() end)
              if ok_k and unwrapped_k ~= nil then
                key_val = unwrapped_k
              end
            end
            add_unique_handle(handles, key_val)

            if stop_audio then
              local audio_comp = v_ref
              if type(v_ref) == "userdata" and v_ref.get ~= nil then
                local ok_v, unwrapped_v = pcall(function() return v_ref:get() end)
                if ok_v and unwrapped_v ~= nil then
                  audio_comp = unwrapped_v
                end
              end
              if UEBridge.IsValidObject(audio_comp) then
                if UEBridge.SafeInvoke(audio_comp, "Stop") then
                  stopped_audio_count = stopped_audio_count + 1
                end
              end
            end
          end)
        end
      end)
    end
  end

  -- Source 2: WBP_InteractionPrompt_SkipDialogueLine_C.CurrentPlayingDialogueStateHandle (TArray)
  local prompt = UEBridge.IsLiveRuntimeObject(cached_skip_prompt) and cached_skip_prompt
    or UEBridge.FindLiveWidget("WBP_InteractionPrompt_SkipDialogueLine_C", "WBP_HudLayer_C", "WBP_InteractionPrompt_SkipDialogueLine", SKIP_PROMPT_CLASS)
  if UEBridge.IsLiveRuntimeObject(prompt) then
    cached_skip_prompt = prompt
    local raw, ok = UEBridge.SafeGetProperty(prompt, "CurrentPlayingDialogueStateHandle")
    if ok and raw ~= nil then
      local ok_num, arr_num = pcall(function()
        if raw.GetArrayNum ~= nil then
          return raw:GetArrayNum()
        end
        return nil
      end)
      if ok_num and type(arr_num) == "number" then
        for i = 1, math.min(arr_num, 8) do
          local ok_el, el = pcall(function() return raw[i] end)
          if ok_el and el ~= nil then
            add_unique_handle(handles, el)
          end
        end
      else
        add_unique_handle(handles, raw)
      end
    end
  end

  -- Source 3: Recently captured handles from DialoguePlaybackComponent:StartDialogueLineTimer / DisplayDialogueLine
  local now = UEBridge.now_sec()
  for i = #recent_dialogue_handles, 1, -1 do
    local entry = recent_dialogue_handles[i]
    if entry and (now - entry.at) <= HANDLE_TTL_SEC then
      add_unique_handle(handles, entry.handle)
    end
  end

  return handles, stopped_audio_count
end

-- Fast-forward any active dialogue/gesture AnimMontage at 20x speed so OnMontageEnded & AnimNotifies
-- complete cleanly (never triggering OnMontageInterrupted / OnCancelled).
local function fast_forward_character_montage(actor)
  if not UEBridge.IsValidObject(actor) then
    return false
  end
  local mesh = UEBridge.SafeGetProperty(actor, "Mesh")
  if not UEBridge.IsValidObject(mesh) then
    mesh = UEBridge.SafeGetProperty(actor, "BodyMesh")
  end
  if not UEBridge.IsValidObject(mesh) then
    return false
  end
  local ok_ai, anim_inst = UEBridge.SafeInvoke(mesh, "GetAnimInstance")
  if not ok_ai or not UEBridge.IsValidObject(anim_inst) then
    return false
  end
  local ok_m, active_montage = UEBridge.SafeInvoke(anim_inst, "GetCurrentActiveMontage")
  if not ok_m or not UEBridge.IsValidObject(active_montage) then
    return false
  end
  local ok_rate = UEBridge.SafeInvoke(anim_inst, "Montage_SetPlayRate", active_montage, SKIP_MONTAGE_PLAY_RATE) == true
  if ok_rate then
    -- Restore normal 1.0x play rate shortly after so shared montages never stay accelerated.
    local captured_ai = anim_inst
    local captured_m = active_montage
    UEBridge.SafeExecuteWithDelay(math.floor(350), function()
      if UEBridge.IsValidObject(captured_ai) and UEBridge.IsValidObject(captured_m) then
        UEBridge.SafeInvoke(captured_ai, "Montage_SetPlayRate", captured_m, 1.0)
      end
    end)
  end
  return ok_rate
end

local function resolve_preferred_interactable_actor(local_ch)
  if not UEBridge.IsValidObject(local_ch) then
    return nil
  end
  local pic = UEBridge.SafeGetProperty(local_ch, "PlayerInteractionComponent")
  if not UEBridge.IsValidObject(pic) then
    pic = UEBridge.SafeGetProperty(local_ch, "PlayerInteraction")
  end
  if UEBridge.IsValidObject(pic) then
    local ok_a, actor = UEBridge.SafeInvoke(pic, "GetPreferredInteractableActor")
    if ok_a and UEBridge.IsValidObject(actor) then
      return actor
    end
  end
  return nil
end

local function is_shift_report_active()
  local widget = UEBridge.IsLiveRuntimeObject(cached_shift_report) and cached_shift_report
    or UEBridge.FindLiveWidget("WBP_ShiftEndReport_C", "WBP_WritingReports_App_C", "WBP_ShiftEndReport", SHIFT_REPORT_CLASS)
  if not UEBridge.IsLiveRuntimeObject(widget) then
    return false, nil
  end
  cached_shift_report = widget
  local active, ok = UEBridge.SafeGetProperty(widget, "bIsWidgetActive")
  if ok and active == true then
    return true, widget
  end
  return false, widget
end

local function skip_shift_end_report(widget)
  if not UEBridge.IsLiveRuntimeObject(widget) then
    return false
  end
  local acted = false
  local app = UEBridge.FindLiveWidget(
    "WBP_WritingReports_App_C",
    nil,
    nil,
    "/Game/Core/Game/GUI/Computer/WritingReports/WBP_WritingReports_App.WBP_WritingReports_App_C"
  )
  if UEBridge.IsLiveRuntimeObject(app) then
    acted = UEBridge.SafeInvoke(app, "SkipAnimation") == true or acted
    UEBridge.SafeInvoke(app, "EnableLeaveButton")
  end
  -- SHF-08b: Never leave encounter summary / score totals hidden at 0 after skipping animations.
  UEBridge.SafeInvoke(widget, "PlaySetEntered")
  UEBridge.SafeInvoke(widget, "SetEncounterListEntered")
  UEBridge.SafeInvoke(widget, "PlayScoreEntered")
  if not acted then
    acted = UEBridge.SafeInvoke(widget, "StopAllAnimations") == true or acted
    acted = UEBridge.SafeInvoke(widget, "HandleEnterAnimationFinished") == true or acted
    acted = UEBridge.SafeInvoke(widget, "OnCountupFinished") == true or acted
    acted = UEBridge.SafeInvoke(widget, "HandleFinishedUpdatingProgressBar") == true or acted
  end
  if acted then
    PatrolRules.mark_dialogue_skipped(state, UEBridge.now_sec(), true)
    ModLog.Info(string.format("DialogueSkipFix fast-skipped WBP_ShiftEndReport_C animations (total=%d).", state.report_skip_count))
  end
  return acted
end

local function finish_dialogue_handles(mgr, playback, handles, stop_audio)
  local acted = false
  local speaker_actors = {}
  local montages_ff = 0

  for i = 1, #handles do
    local h = handles[i]
    if UEBridge.IsValidObject(playback) then
      local ok_sp, sp = UEBridge.SafeInvoke(playback, "GetDialogueSpeakerFromStateHandle", h)
      if ok_sp and UEBridge.IsValidObject(sp) then
        speaker_actors[#speaker_actors + 1] = sp
      end
      local ok_rc, rc = UEBridge.SafeInvoke(playback, "GetDialogueRecipientFromStateHandle", h)
      if ok_rc and UEBridge.IsValidObject(rc) then
        speaker_actors[#speaker_actors + 1] = rc
      end
    end
    if UEBridge.IsValidObject(mgr) then
      if stop_audio then
        acted = UEBridge.SafeInvoke(mgr, "StopSound", h) == true or acted
      end
      acted = UEBridge.SafeInvoke(mgr, "Server_SkipDialogueLine", h) == true or acted
      if UEBridge.HasServerAuthority() then
        acted = UEBridge.SafeInvoke(mgr, "Authority_HandleDialoguePlaybackFinished", h) == true or acted
      end
    end
    if UEBridge.IsValidObject(playback) then
      acted = UEBridge.SafeInvoke(playback, "HandleDialogueLineFinished", h) == true or acted
    end
  end

  local local_ch = UEBridge.GetLocalPlayerCharacter()
  if UEBridge.IsValidObject(local_ch) then
    if fast_forward_character_montage(local_ch) then
      montages_ff = montages_ff + 1
      acted = true
    end
    local target_npc = resolve_preferred_interactable_actor(local_ch)
    if UEBridge.IsValidObject(target_npc) then
      speaker_actors[#speaker_actors + 1] = target_npc
    end
  end
  for i = 1, #speaker_actors do
    if fast_forward_character_montage(speaker_actors[i]) then
      montages_ff = montages_ff + 1
      acted = true
    end
  end

  return acted, montages_ff
end

local function invoke_cheat_skip()
  local pc = UEBridge.GetLocalPlayerController()
  if not UEBridge.IsValidObject(pc) then
    return false
  end
  local cm = UEBridge.SafeGetProperty(pc, "CheatManager")
  if UEBridge.IsValidObject(cm) then
    return UEBridge.SafeInvoke(cm, "Ps_SkipCurrentDialogue") == true
  end
  return false
end

local function execute_dialogue_skip(decision, explicit_handle)
  if in_skip_execution then
    return false
  end
  in_skip_execution = true

  local mgr = resolve_dialogue_manager()
  local playback = resolve_playback_component(mgr)
  tune_dialogue_manager(mgr, playback)

  local handles, stopped_audio = read_active_dialogue_handles_and_stop_vos(mgr, decision.should_stop_audio == true)
  if explicit_handle ~= nil then
    add_unique_handle(handles, explicit_handle)
  end

  local cheat_ok = false
  if decision.use_cheat_fallback then
    cheat_ok = invoke_cheat_skip()
  end

  local acted, montages_ff = finish_dialogue_handles(mgr, playback, handles, decision.should_stop_audio == true)
  acted = acted or cheat_ok or (stopped_audio > 0)

  -- Short follow-up pass (80 ms) to catch the next queued line / response montage cleanly.
  if decision.should_finish_playback then
    local captured_mgr = mgr
    local captured_playback = playback
    local stop_audio = (decision.should_stop_audio == true)
    UEBridge.SafeExecuteWithDelay(math.floor(80), function()
      local local_ch = UEBridge.GetLocalPlayerCharacter()
      if UEBridge.IsValidObject(local_ch) then
        fast_forward_character_montage(local_ch)
        local npc = resolve_preferred_interactable_actor(local_ch)
        if UEBridge.IsValidObject(npc) then
          fast_forward_character_montage(npc)
        end
      end
      if UEBridge.IsValidObject(captured_playback) then
        local ok_play, is_playing = UEBridge.SafeInvoke(captured_playback, "IsPlayingAnyDialogue")
        if ok_play and is_playing == true then
          local next_handles = read_active_dialogue_handles_and_stop_vos(captured_mgr, stop_audio)
          for i = 1, #next_handles do
            UEBridge.SafeInvoke(captured_playback, "HandleDialogueLineFinished", next_handles[i])
            if UEBridge.IsValidObject(captured_mgr) and UEBridge.HasServerAuthority() then
              UEBridge.SafeInvoke(captured_mgr, "Authority_HandleDialoguePlaybackFinished", next_handles[i])
            end
          end
        end
      end
    end)
  end

  in_skip_execution = false
  PatrolRules.mark_dialogue_skipped(state, UEBridge.now_sec(), false)
  ModLog.Info(string.format(
    "DialogueSkipFix skipped line (reason=%s, handles=%d, audioStopped=%d, cheatSkip=%s, montages=%d, total=%d).",
    tostring(decision.reason),
    #handles,
    stopped_audio,
    tostring(cheat_ok),
    montages_ff,
    state.skip_count
  ))
  return acted
end

local function on_game_skip_requested(_, param1)
  if in_skip_execution or not mod_cfg or not mod_cfg.DialogueSkipFix.Enabled then
    return
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return
  end
  local explicit_handle = nil
  if param1 ~= nil then
    local ok_h, h = pcall(function() return param1:get() end)
    if ok_h and h ~= nil then
      explicit_handle = h
      remember_dialogue_handle(h)
    end
  end
  local decision = PatrolRules.evaluate_dialogue_skip(state, {
    skip_requested = true,
    dialogue_playing = true,
  }, UEBridge.now_sec(), mod_cfg.DialogueSkipFix)
  if decision.should_skip_dialogue then
    execute_dialogue_skip(decision, explicit_handle)
  end
end

function DialogueSkipFix.trigger_manual_skip()
  if not mod_cfg or not mod_cfg.DialogueSkipFix.Enabled then
    return
  end
  local allowed, role, deny_reason = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    ModLog.Once("qol11_denied:" .. tostring(deny_reason), "DEBUG", "DialogueSkipFix skipped (" .. tostring(deny_reason) .. ", role=" .. role .. ").")
    return
  end

  local report_active, report_widget = is_shift_report_active()
  local active_handles = read_active_dialogue_handles_and_stop_vos(nil, false)
  if not report_active and #active_handles == 0 then
    ModLog.Debug("DialogueSkipFix skipped on Pause->Unstuck: no active dialogue or shift report.")
    return
  end
  local decision = PatrolRules.evaluate_dialogue_skip(state, {
    manual_trigger = true,
    shift_report_active = report_active,
    dialogue_playing = (#active_handles > 0),
  }, UEBridge.now_sec(), mod_cfg.DialogueSkipFix)

  if decision.should_skip_report then
    skip_shift_end_report(report_widget)
  elseif decision.should_skip_dialogue then
    execute_dialogue_skip(decision, nil)
  end
end

function DialogueSkipFix.init(cfg)
  mod_cfg = cfg
  state = PatrolRules.create_dialogue_skip_state()
  cached_dialogue_mgr = nil
  cached_playback_comp = nil
  cached_skip_prompt = nil
  cached_shift_report = nil
  recent_dialogue_handles = {}
  in_skip_execution = false

  local sec = cfg.DialogueSkipFix
  if not sec or not sec.Enabled then
    ModLog.Debug("DialogueSkipFix disabled in config.ini.")
    return
  end

  UEBridge.SafeNotifyOnNewObject(DIALOGUE_MANAGER_CLASS, function(obj)
    cached_dialogue_mgr = obj
    cached_playback_comp = nil
    UEBridge.SafeExecuteWithDelay(math.floor(200), function()
      tune_dialogue_manager(obj, nil)
    end)
  end)

  UEBridge.SafeNotifyOnNewObject(SKIP_PROMPT_CLASS, function(obj)
    cached_skip_prompt = obj
    if sec.AlwaysAllowDialogueSkip then
      UEBridge.SafeSetProperty(obj, "bPlayerCanSkipLine", true)
    end
  end)

  UEBridge.SafeNotifyOnNewObject(SHIFT_REPORT_CLASS, function(obj)
    cached_shift_report = obj
  end)

  UEBridge.SafeRegisterHook("QOL11.DialogueMgrBeginPlay", DIALOGUE_MGR_BEGIN_HOOKS, nil, function(self_ctx)
    local mgr = self_ctx and self_ctx:get() or nil
    if UEBridge.IsValidObject(mgr) then
      cached_dialogue_mgr = mgr
      cached_playback_comp = nil
      tune_dialogue_manager(mgr, nil)
    end
  end)

  -- Capture live DialoguePlaybackComponent & FDialoguePlaybackStateHandle on every started line.
  UEBridge.SafeRegisterHook("QOL11.StartLineTimer", START_LINE_TIMER_HOOKS, function(self_ctx, param1)
    local comp = self_ctx and self_ctx:get() or nil
    if UEBridge.IsValidObject(comp) then
      cached_playback_comp = comp
      tune_dialogue_manager(nil, comp)
    end
    if param1 ~= nil then
      local ok_h, h = pcall(function() return param1:get() end)
      if ok_h and h ~= nil then
        remember_dialogue_handle(h)
      end
    end
  end)

  UEBridge.SafeRegisterHook("QOL11.SubtitleDisplayLine", SUBTITLE_DISPLAY_HOOKS, function(_, param1)
    if param1 ~= nil then
      local ok_h, h = pcall(function() return param1:get() end)
      if ok_h and h ~= nil then
        remember_dialogue_handle(h)
      end
    end
  end)

  UEBridge.SafeRegisterHook("QOL11.TrySkipDialogue", TRY_SKIP_CHAR_HOOKS, nil, on_game_skip_requested)
  UEBridge.SafeRegisterHook("QOL11.SkipRequested", DIALOGUE_SKIP_REQ_HOOKS, nil, on_game_skip_requested)

  UEBridge.SafeRegisterHook("QOL11.SkipPromptInit", SKIP_PROMPT_INIT_HOOKS, nil, function(self_ctx)
    local w = self_ctx and self_ctx:get() or nil
    if UEBridge.IsLiveRuntimeObject(w) then
      cached_skip_prompt = w
      if sec.AlwaysAllowDialogueSkip then
        UEBridge.SafeSetProperty(w, "bPlayerCanSkipLine", true)
      end
    end
  end)

  UEBridge.SafeRegisterHook("QOL11.SkipPromptShow", SKIP_PROMPT_SHOW_HOOKS, nil, function(self_ctx)
    local w = self_ctx and self_ctx:get() or nil
    if UEBridge.IsLiveRuntimeObject(w) then
      cached_skip_prompt = w
      if sec.AlwaysAllowDialogueSkip then
        UEBridge.SafeSetProperty(w, "bPlayerCanSkipLine", true)
      end
    end
  end)

  if sec.FastSkipShiftReport then
    UEBridge.SafeRegisterHook("QOL11.ShiftReportActivate", SHIFT_REPORT_ACTIVATE_HOOKS, nil, function(self_ctx)
      local w = self_ctx and self_ctx:get() or nil
      if UEBridge.IsLiveRuntimeObject(w) then
        cached_shift_report = w
        -- Delay past ShiftEndFix SHF-08b SetViewData resyncs (700ms / 1800ms / 3500ms) so Coop stats always populate first.
        UEBridge.SafeExecuteWithDelay(math.floor(4000), function()
          if UEBridge.IsLiveRuntimeObject(w) then
            local decision = PatrolRules.evaluate_dialogue_skip(state, {
              shift_report_active = true,
              report_skip = true,
            }, UEBridge.now_sec(), mod_cfg.DialogueSkipFix)
            if decision.should_skip_report then
              skip_shift_end_report(w)
            end
          end
        end)
      end
    end)
  end

  UEBridge.RegisterNativeUnstuckHandler("DialogueSkipFix.ForceSkip", DialogueSkipFix.trigger_manual_skip)
end

return DialogueSkipFix
