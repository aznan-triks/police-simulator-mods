-- QOL-14: NPC Investigation Notebook (auto-updated right-side note card in citizen dialogue menu, ClientSafe).
-- Native integration (zero custom keybinds, zero spoilers):
--   * Captures ONLY findings actually discovered by the player's character:
--       1. Intuition clues displayed on WBP_Intuition_C (in the player's own game language: e.g. expired ID,
--          red eyes, alcohol smell, expired insurance, stolen ID).
--       2. Document / BackgroundCheck facts once the player checks the citizen's ID/documents
--          (WBP_DocumentHud_C:HandleShowDocuments & EncounterEntityHistoryComponent:AddNpcToHistory).
--       3. DUI test & frisk/search results once performed (GA_DUI_AlcoholTest_C, GA_DUI_DrugTest_C,
--          GA_FriskNpc_C, GA_SearchNpc_C).
--   * Displays the auto-updated citizen note card in the native right-side panel of the dialogue/interaction
--     wheel (WBP_InteractionWheelLayer_C -> WBP_RadialMenuStack_C -> WBP_RadialMenuToolTipPanel ->
--     WBP_RadialMenuAdditionalInfoItem_CustomInfo), never clobbering existing element tooltips.
-- Zero FindAllOf scans, zero ReceiveTick hooks.
-- Layer: src/Hooks/.

local ModLog = require("mod_log")
local UEBridge = require("ue_bridge")
local PatrolRules = require("patrol_rules")

local NpcNotebook = {}

local mod_cfg = nil
local state = PatrolRules.create_npc_notebook_state()
local cached_wheel_layer = nil
local cached_radial_stack = nil
local cached_info_panel = nil
local cached_intuition_widget = nil
local last_interacted_npc = nil
local last_interacted_npc_id = nil
local last_world_name = nil

-- UE4 ESlateVisibility enum values
local VISIBILITY_HIT_TEST_INVISIBLE = 3

local WHEEL_LAYER_CLASS = "/Game/Core/Game/GUI/RadialMenu/Interaction/WBP_InteractionWheelLayer.WBP_InteractionWheelLayer_C"
local RADIAL_STACK_CLASS = "/Game/Core/Game/GUI/RadialMenu/WBP_RadialMenuStack.WBP_RadialMenuStack_C"
local INFO_PANEL_CLASS = "/Game/Core/Game/GUI/RadialMenu/WBP_RadialMenuAdditionalInfoPanel.WBP_RadialMenuAdditionalInfoPanel_C"
local INTUITION_CLASS = "/Game/Core/Game/GUI/WBP_Intuition.WBP_Intuition_C"
local DOCUMENT_HUD_CLASS = "/Game/Core/Game/GUI/Layers/PlayerCharacter/WBP_DocumentHud.WBP_DocumentHud_C"

local WHEEL_INIT_HOOKS = {
  "/Game/Core/Game/GUI/RadialMenu/Interaction/WBP_InteractionWheelLayer.WBP_InteractionWheelLayer_C:InitializeWithMenuStack",
  "Function /Game/Core/Game/GUI/RadialMenu/Interaction/WBP_InteractionWheelLayer.WBP_InteractionWheelLayer_C:InitializeWithMenuStack",
}

local WHEEL_VIS_HOOKS = {
  "/Game/Core/Game/GUI/RadialMenu/Interaction/WBP_InteractionWheelLayer.WBP_InteractionWheelLayer_C:OnLayerVisibilityChanged",
  "Function /Game/Core/Game/GUI/RadialMenu/Interaction/WBP_InteractionWheelLayer.WBP_InteractionWheelLayer_C:OnLayerVisibilityChanged",
}

local RADIAL_ACTIVE_ELEM_HOOKS = {
  "/Game/Core/Game/GUI/RadialMenu/WBP_RadialMenuStack.WBP_RadialMenuStack_C:BlueprintHandleActiveElementChanged",
  "Function /Game/Core/Game/GUI/RadialMenu/WBP_RadialMenuStack.WBP_RadialMenuStack_C:BlueprintHandleActiveElementChanged",
}

local RADIAL_UPDATE_TOOLTIP_HOOKS = {
  "/Game/Core/Game/GUI/RadialMenu/WBP_RadialMenuStack.WBP_RadialMenuStack_C:UpdateTooltipPanel",
  "Function /Game/Core/Game/GUI/RadialMenu/WBP_RadialMenuStack.WBP_RadialMenuStack_C:UpdateTooltipPanel",
}

local RADIAL_RESET_TOOLTIP_HOOKS = {
  "/Game/Core/Game/GUI/RadialMenu/WBP_RadialMenuStack.WBP_RadialMenuStack_C:ResetTooltip",
  "Function /Game/Core/Game/GUI/RadialMenu/WBP_RadialMenuStack.WBP_RadialMenuStack_C:ResetTooltip",
}

local INTUITION_STIMULUS_HOOKS = {
  "/Game/Core/Game/GUI/WBP_Intuition.WBP_Intuition_C:SetupWidgetForStimulus",
  "Function /Game/Core/Game/GUI/WBP_Intuition.WBP_Intuition_C:SetupWidgetForStimulus",
  "/Game/Core/Game/GUI/WBP_Intuition.WBP_Intuition_C:OnNewStimulusPerceived_Event",
  "Function /Game/Core/Game/GUI/WBP_Intuition.WBP_Intuition_C:OnNewStimulusPerceived_Event",
}

local DOCUMENT_SHOW_HOOKS = {
  "/Game/Core/Game/GUI/Layers/PlayerCharacter/WBP_DocumentHud.WBP_DocumentHud_C:HandleShowDocuments",
  "Function /Game/Core/Game/GUI/Layers/PlayerCharacter/WBP_DocumentHud.WBP_DocumentHud_C:HandleShowDocuments",
}

local HISTORY_ADD_NPC_HOOKS = {
  "/Script/Boston.EncounterEntityHistoryComponent:AddNpcToHistory",
  "Function /Script/Boston.EncounterEntityHistoryComponent:AddNpcToHistory",
}

local DUI_ALCOHOL_END_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/DUI/GA_DUI_AlcoholTest.GA_DUI_AlcoholTest_C:K2_OnEndAbility",
  "Function /Game/Core/Game/Abilities/Actions/DUI/GA_DUI_AlcoholTest.GA_DUI_AlcoholTest_C:K2_OnEndAbility",
}

local DUI_DRUG_END_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/DUI/GA_DUI_DrugTest.GA_DUI_DrugTest_C:K2_OnEndAbility",
  "Function /Game/Core/Game/Abilities/Actions/DUI/GA_DUI_DrugTest.GA_DUI_DrugTest_C:K2_OnEndAbility",
}

local FRISK_END_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_FriskNpc.GA_FriskNpc_C:K2_OnEndAbility",
  "Function /Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_FriskNpc.GA_FriskNpc_C:K2_OnEndAbility",
}

local SEARCH_NPC_END_HOOKS = {
  "/Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpc_Base.GA_SearchNpc_Base_C:K2_OnEndAbility",
  "Function /Game/Core/Game/Abilities/Actions/FriskingAndSearching/GA_SearchNpc_Base.GA_SearchNpc_Base_C:K2_OnEndAbility",
}

local CLIENT_RESTART_HOOKS = {
  "/Script/Engine.PlayerController:ClientRestart",
}

local function is_npc_actor(actor)
  if not UEBridge.IsValidObject(actor) then
    return false
  end
  local name = UEBridge.GetFullNameSafe(actor)
  return name:find("HumanoidNpcActor", 1, true) ~= nil or name:find("Pedestrian", 1, true) ~= nil
end

local function resolve_current_target_npc()
  local ch = UEBridge.GetLocalPlayerCharacter()
  if UEBridge.IsValidObject(ch) then
    local pic = UEBridge.SafeGetProperty(ch, "PlayerInteractionComponent")
    if not UEBridge.IsValidObject(pic) then
      pic = UEBridge.SafeGetProperty(ch, "PlayerInteraction")
    end
    if UEBridge.IsValidObject(pic) then
      local ok_a, actor = UEBridge.SafeInvoke(pic, "GetPreferredInteractableActor")
      if ok_a and UEBridge.IsValidObject(actor) then
        if is_npc_actor(actor) then
          last_interacted_npc = actor
          last_interacted_npc_id = UEBridge.GetFullNameSafe(actor)
          return actor, last_interacted_npc_id
        end
        -- Actively targeting a non-NPC (car, trunk, parking meter): never show a previous citizen's notepad.
        return nil, nil
      end
    end
  end
  if UEBridge.IsValidObject(last_interacted_npc) then
    return last_interacted_npc, last_interacted_npc_id or UEBridge.GetFullNameSafe(last_interacted_npc)
  end
  return nil, last_interacted_npc_id
end

local function resolve_info_panel(explicit_stack)
  if UEBridge.IsLiveRuntimeObject(explicit_stack) then
    cached_radial_stack = explicit_stack
    local p = UEBridge.SafeGetProperty(explicit_stack, "WBP_RadialMenuToolTipPanel")
    if UEBridge.IsLiveRuntimeObject(p) then
      cached_info_panel = p
      return p
    end
  end
  if UEBridge.IsLiveRuntimeObject(cached_radial_stack) then
    local p = UEBridge.SafeGetProperty(cached_radial_stack, "WBP_RadialMenuToolTipPanel")
    if UEBridge.IsLiveRuntimeObject(p) then
      cached_info_panel = p
      return p
    end
  end
  if UEBridge.IsLiveRuntimeObject(cached_wheel_layer) then
    local stack = UEBridge.SafeGetProperty(cached_wheel_layer, "WBP_RadialMenuStack")
    if UEBridge.IsLiveRuntimeObject(stack) then
      cached_radial_stack = stack
      local p = UEBridge.SafeGetProperty(stack, "WBP_RadialMenuToolTipPanel")
      if UEBridge.IsLiveRuntimeObject(p) then
        cached_info_panel = p
        return p
      end
    end
  end
  if UEBridge.IsLiveRuntimeObject(cached_info_panel) then
    return cached_info_panel
  end
  local found = UEBridge.FindLiveWidget("WBP_RadialMenuAdditionalInfoPanel_C", "WBP_RadialMenuStack_C", "WBP_RadialMenuToolTipPanel", INFO_PANEL_CLASS)
  if UEBridge.IsLiveRuntimeObject(found) then
    cached_info_panel = found
    return found
  end
  return nil
end

local function render_notebook_card(explicit_stack)
  if not mod_cfg or not mod_cfg.NpcNotebook.Enabled then
    return false
  end
  local allowed = UEBridge.CanRunModule("ClientSafe", mod_cfg)
  if not allowed then
    return false
  end

  local npc, npc_id = resolve_current_target_npc()
  -- Only render the citizen notebook when talking to a citizen (never on car/parking-meter wheels).
  if not npc_id or npc_id == "" then
    return false
  end
  if UEBridge.IsValidObject(npc) and not is_npc_actor(npc) then
    return false
  end

  local panel = resolve_info_panel(explicit_stack)
  if not UEBridge.IsLiveRuntimeObject(panel) then
    return false
  end

  local card = PatrolRules.format_npc_notebook(state, npc_id, nil, UEBridge.now_sec(), mod_cfg.NpcNotebook)
  if not card.should_show then
    return false
  end

  -- Preserve any native sidebar custom tooltip if the game already populated one for the hovered action.
  local body_to_show = card.body
  local has_native, ok_hn = UEBridge.SafeGetProperty(panel, "bHasCustomText")
  if ok_hn and has_native == true then
    local native_ft, ok_nt = UEBridge.SafeGetProperty(panel, "CustomText")
    if ok_nt and native_ft ~= nil then
      local native_str = UEBridge.FTextToString(native_ft)
      if native_str ~= "" and native_str:find(card.heading, 1, true) == nil and native_str:find(card.body, 1, true) == nil then
        body_to_show = card.body .. "\n\n" .. native_str
      end
    end
  end

  local full_ftext = UEBridge.MakeFText(body_to_show)
  local heading_ftext = UEBridge.MakeFText(card.heading)
  if full_ftext == nil then
    return false
  end

  local ok_upd = UEBridge.SafeInvoke(panel, "UpdateCustomInfo", true, full_ftext)
  UEBridge.SafeInvoke(panel, "SetVisibility", VISIBILITY_HIT_TEST_INVISIBLE)

  local custom_item = UEBridge.SafeGetProperty(panel, "WBP_RadialMenuAdditionalInfoItem_CustomInfo")
  if UEBridge.IsValidObject(custom_item) then
    UEBridge.SafeInvoke(custom_item, "SetVisibility", VISIBILITY_HIT_TEST_INVISIBLE)
    local tb_head = UEBridge.SafeGetProperty(custom_item, "TextBlock_Heading")
    if UEBridge.IsValidObject(tb_head) and heading_ftext ~= nil then
      UEBridge.SafeInvoke(tb_head, "SetText", heading_ftext)
    end
    local tb_text = UEBridge.SafeGetProperty(custom_item, "TextBlock_Text")
    if UEBridge.IsValidObject(tb_text) then
      UEBridge.SafeInvoke(tb_text, "SetText", full_ftext)
    end
  end

  if ok_upd or UEBridge.IsValidObject(custom_item) then
    ModLog.Once("qol14_rendered", "INFO", string.format("NpcNotebook displayed right-side card (%s, entries=%d).", card.heading, card.entry_count))
    return true
  end
  return false
end

local function schedule_render(delay_ms, stack)
  UEBridge.SafeExecuteWithDelay(math.floor(delay_ms or 60), function()
    render_notebook_card(stack)
  end)
end

local function record_finding_and_refresh(npc_actor, npc_label, finding_key, finding_text)
  local npc_id = nil
  if UEBridge.IsValidObject(npc_actor) and is_npc_actor(npc_actor) then
    last_interacted_npc = npc_actor
    npc_id = UEBridge.GetFullNameSafe(npc_actor)
    last_interacted_npc_id = npc_id
  else
    local _, cur_id = resolve_current_target_npc()
    npc_id = cur_id
  end
  if not npc_id or npc_id == "" then
    return false
  end
  local added = PatrolRules.record_npc_finding(state, npc_id, npc_label, finding_key, finding_text, UEBridge.now_sec(), mod_cfg.NpcNotebook)
  if added then
    ModLog.Debug(string.format("NpcNotebook recorded [%s] '%s' for %s.", tostring(finding_key), tostring(finding_text), tostring(npc_label or npc_id)))
    schedule_render(80, nil)
  end
  return added
end

-- Source 1: Capture player-perceived intuition messages from WBP_Intuition_C (already localized!).
local function on_intuition_shown(self_ctx)
  if not mod_cfg or not mod_cfg.NpcNotebook.Enabled or not mod_cfg.NpcNotebook.CaptureIntuitionClues then
    return
  end
  local w = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsLiveRuntimeObject(w) then
    return
  end
  cached_intuition_widget = w

  UEBridge.SafeExecuteWithDelay(math.floor(120), function()
    if not UEBridge.IsLiveRuntimeObject(w) then
      return
    end
    local msg_str = ""
    local msg_tb = UEBridge.SafeGetProperty(w, "Message")
    if UEBridge.IsValidObject(msg_tb) then
      local ok_g, ft = UEBridge.SafeInvoke(msg_tb, "GetText")
      if ok_g and ft ~= nil then
        msg_str = UEBridge.FTextToString(ft)
      end
    end
    if msg_str == "" then
      local custom_msg, ok_cm = UEBridge.SafeGetProperty(w, "CustomMessage")
      if ok_cm and custom_msg ~= nil then
        msg_str = UEBridge.FTextToString(custom_msg)
      end
    end
    if msg_str == "" or msg_str:find("No Feedback", 1, true) ~= nil then
      return
    end

    -- Resolve the NPC linked to this intuition (TargetedActors[1] or currently targeted NPC).
    local target_npc = nil
    local targets, ok_t = UEBridge.SafeGetProperty(w, "TargetedActors")
    if ok_t and targets ~= nil then
      pcall(function()
        local n = (targets.GetArrayNum ~= nil) and targets:GetArrayNum() or #targets
        if type(n) == "number" and n >= 1 then
          local cand = targets[1]
          if UEBridge.IsValidObject(cand) and is_npc_actor(cand) then
            target_npc = cand
          end
        end
      end)
    end
    record_finding_and_refresh(target_npc, nil, "intuition:" .. string.lower(msg_str), msg_str)
  end)
end

-- Source 2: Inspect revealed documents / EncounterEntityHistoryComponent ONLY after player checks documents.
local function capture_history_facts_for_npc(npc_actor)
  if not mod_cfg or not mod_cfg.NpcNotebook.Enabled or not mod_cfg.NpcNotebook.CaptureDocumentChecks then
    return
  end
  local gs = UEBridge.GetGameState()
  if not UEBridge.IsValidObject(gs) then
    return
  end
  local hist = nil
  local ok_h, h_comp = UEBridge.SafeInvoke(gs, "GetEncounterEntityHistoryComponent")
  if ok_h and UEBridge.IsValidObject(h_comp) then
    hist = h_comp
  else
    hist = UEBridge.SafeGetProperty(gs, "EncounterEntityHistoryComponent")
  end
  if not UEBridge.IsValidObject(hist) then
    return
  end

  local ok_dd, entries = UEBridge.SafeInvoke(hist, "GetDisplayData")
  if not ok_dd or entries == nil then
    return
  end

  -- Inspect the most recent entry (just added/checked by the player).
  pcall(function()
    local n = (entries.GetArrayNum ~= nil) and entries:GetArrayNum() or #entries
    if type(n) ~= "number" or n <= 0 then
      return
    end
    local entry = entries[n]
    if entry == nil then
      return
    end
    local id_data = entry.IdentityData or entry
    local full_name = nil
    if id_data ~= nil then
      local fn = id_data.FirstName and UEBridge.FTextToString(id_data.FirstName) or ""
      local ln = id_data.LastName and UEBridge.FTextToString(id_data.LastName) or ""
      local combined = (fn .. " " .. ln):gsub("^%s+", ""):gsub("%s+$", "")
      if combined ~= "" then
        full_name = combined
      end
      if id_data.bHasOpenWarrant == true then
        record_finding_and_refresh(npc_actor, full_name, "doc:open_warrant", "Mandat d'arrêt actif")
      end
      if id_data.bIsUsingStolenId == true then
        record_finding_and_refresh(npc_actor, full_name, "doc:stolen_id", "Pièce d'identité volée")
      end
      if id_data.bIsMissingProfile == true then
        record_finding_and_refresh(npc_actor, full_name, "doc:fake_id", "Fausse identité (profil introuvable)")
      end
      if id_data.bHasInsurance == false then
        record_finding_and_refresh(npc_actor, full_name, "doc:no_insurance", "Aucune assurance valide")
      end
      if id_data.bHasConcealedWeaponPermit == false and id_data.bHasValidGunPermit == false then
        -- Only record gun permit absence if already flagged; do not spam innocent citizens.
      elseif id_data.bHasConcealedWeaponPermit == true and id_data.bHasValidGunPermit == false then
        record_finding_and_refresh(npc_actor, full_name, "doc:expired_gun_permit", "Permis de port d'arme expiré/invalide")
      end
    end
    if entry.bIsNpvReportedStolen == true then
      record_finding_and_refresh(npc_actor, full_name, "doc:stolen_vehicle", "Véhicule signalé volé")
    end
  end)
end

local function on_document_hud_shown(self_ctx)
  if not mod_cfg or not mod_cfg.NpcNotebook.Enabled or not mod_cfg.NpcNotebook.CaptureDocumentChecks then
    return
  end
  local doc_hud = self_ctx and self_ctx:get() or nil
  local npc = resolve_current_target_npc()
  if UEBridge.IsLiveRuntimeObject(doc_hud) then
    local is_fake_ins, ok_fi = UEBridge.SafeGetProperty(doc_hud, "bIsFakeInsurance")
    if ok_fi and is_fake_ins == true then
      record_finding_and_refresh(npc, nil, "doc:fake_insurance", "Fausse assurance")
    end
  end
  UEBridge.SafeExecuteWithDelay(math.floor(300), function()
    capture_history_facts_for_npc(npc)
  end)
end

-- Source 3: DUI tests & Frisk/Search results once actually completed.
local function on_dui_ability_end(kind, self_ctx)
  if not mod_cfg or not mod_cfg.NpcNotebook.Enabled or not mod_cfg.NpcNotebook.CaptureDuiAndSearchResults then
    return
  end
  local ab = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(ab) then
    return
  end
  local cancelled, ok_c = UEBridge.SafeGetProperty(ab, "bWasCancelled")
  if ok_c and cancelled == true then
    return
  end
  local npc = nil
  local ok_inpc, found = UEBridge.SafeInvoke(ab, "GetInteractibleNpc")
  if ok_inpc and UEBridge.IsValidObject(found) then
    npc = found
  else
    npc = UEBridge.SafeGetProperty(ab, "InteractibleActor")
  end
  local pos, ok_p = UEBridge.SafeGetProperty(ab, "bIsTestPositive")
  if ok_p and type(pos) == "boolean" then
    if kind == "alcohol" then
      record_finding_and_refresh(npc, nil, "dui:alcohol", pos and "Alcootest POSITIF" or "Alcootest négatif")
    else
      record_finding_and_refresh(npc, nil, "dui:drug", pos and "Test drogue POSITIF" or "Test drogue négatif")
    end
  end
end

local function on_frisk_or_search_end(kind, self_ctx)
  if not mod_cfg or not mod_cfg.NpcNotebook.Enabled or not mod_cfg.NpcNotebook.CaptureDuiAndSearchResults then
    return
  end
  local ab = self_ctx and self_ctx:get() or nil
  if not UEBridge.IsValidObject(ab) then
    return
  end
  local npc = nil
  local ok_inpc, found = UEBridge.SafeInvoke(ab, "GetInteractibleNpc")
  if ok_inpc and UEBridge.IsValidObject(found) then
    npc = found
  else
    npc = UEBridge.SafeGetProperty(ab, "InteractibleActor")
  end
  local found_ev, ok_ev = UEBridge.SafeGetProperty(ab, "FoundEvidence")
  local has_illegal = false
  if ok_ev and found_ev ~= nil then
    if type(found_ev) == "boolean" then
      has_illegal = found_ev
    else
      pcall(function()
        local n = (found_ev.GetArrayNum ~= nil) and found_ev:GetArrayNum() or #found_ev
        if type(n) == "number" and n > 0 then
          has_illegal = true
        end
      end)
    end
  end
  if has_illegal then
    record_finding_and_refresh(npc, nil, "search:" .. kind, (kind == "frisk") and "Objet illégal trouvé (palpation)" or "Objet illégal trouvé (fouille)")
  end
end

function NpcNotebook.init(cfg)
  mod_cfg = cfg
  state = PatrolRules.create_npc_notebook_state()
  cached_wheel_layer = nil
  cached_radial_stack = nil
  cached_info_panel = nil
  cached_intuition_widget = nil
  last_interacted_npc = nil
  last_interacted_npc_id = nil
  last_world_name = nil

  local sec = cfg.NpcNotebook
  if not sec or not sec.Enabled then
    ModLog.Debug("NpcNotebook disabled in config.ini.")
    return
  end

  UEBridge.SafeNotifyOnNewObject(WHEEL_LAYER_CLASS, function(obj)
    cached_wheel_layer = obj
  end)
  UEBridge.SafeNotifyOnNewObject(RADIAL_STACK_CLASS, function(obj)
    cached_radial_stack = obj
  end)
  UEBridge.SafeNotifyOnNewObject(INFO_PANEL_CLASS, function(obj)
    cached_info_panel = obj
  end)
  UEBridge.SafeNotifyOnNewObject(INTUITION_CLASS, function(obj)
    cached_intuition_widget = obj
  end)
  UEBridge.SafeNotifyOnNewObject(DOCUMENT_HUD_CLASS, function(_)
    -- Tracked via HandleShowDocuments hook
  end)

  -- Refresh the right-side note card whenever the citizen interaction wheel opens or changes selection.
  UEBridge.SafeRegisterHook("QOL14.WheelInit", WHEEL_INIT_HOOKS, nil, function(self_ctx)
    local w = self_ctx and self_ctx:get() or nil
    if UEBridge.IsLiveRuntimeObject(w) then
      cached_wheel_layer = w
      schedule_render(80, nil)
    end
  end)
  UEBridge.SafeRegisterHook("QOL14.WheelVis", WHEEL_VIS_HOOKS, nil, function(self_ctx)
    local w = self_ctx and self_ctx:get() or nil
    if UEBridge.IsLiveRuntimeObject(w) then
      cached_wheel_layer = w
      schedule_render(60, nil)
    end
  end)
  UEBridge.SafeRegisterHook("QOL14.RadialActiveElem", RADIAL_ACTIVE_ELEM_HOOKS, nil, function(self_ctx)
    local stack = self_ctx and self_ctx:get() or nil
    if UEBridge.IsLiveRuntimeObject(stack) then
      cached_radial_stack = stack
      schedule_render(40, stack)
    end
  end)
  UEBridge.SafeRegisterHook("QOL14.RadialUpdateTooltip", RADIAL_UPDATE_TOOLTIP_HOOKS, nil, function(self_ctx)
    local stack = self_ctx and self_ctx:get() or nil
    if UEBridge.IsLiveRuntimeObject(stack) then
      cached_radial_stack = stack
      schedule_render(30, stack)
    end
  end)
  UEBridge.SafeRegisterHook("QOL14.RadialResetTooltip", RADIAL_RESET_TOOLTIP_HOOKS, nil, function(self_ctx)
    local stack = self_ctx and self_ctx:get() or nil
    if UEBridge.IsLiveRuntimeObject(stack) then
      cached_radial_stack = stack
      schedule_render(30, stack)
    end
  end)

  -- Finding capture hooks (strictly player-discovered, zero spoilers)
  UEBridge.SafeRegisterHook("QOL14.IntuitionStimulus", INTUITION_STIMULUS_HOOKS, nil, on_intuition_shown)
  UEBridge.SafeRegisterHook("QOL14.DocumentHudShow", DOCUMENT_SHOW_HOOKS, nil, on_document_hud_shown)
  UEBridge.SafeRegisterHook("QOL14.HistoryAddNpc", HISTORY_ADD_NPC_HOOKS, nil, function(_, param1)
    local npc = nil
    if param1 ~= nil then
      local ok_n, n = pcall(function() return param1:get() end)
      if ok_n and UEBridge.IsValidObject(n) then
        npc = n
      end
    end
    UEBridge.SafeExecuteWithDelay(math.floor(250), function()
      capture_history_facts_for_npc(npc)
    end)
  end)

  UEBridge.SafeRegisterHook("QOL14.DuiAlcoholEnd", DUI_ALCOHOL_END_HOOKS, nil, function(self_ctx)
    on_dui_ability_end("alcohol", self_ctx)
  end)
  UEBridge.SafeRegisterHook("QOL14.DuiDrugEnd", DUI_DRUG_END_HOOKS, nil, function(self_ctx)
    on_dui_ability_end("drug", self_ctx)
  end)
  UEBridge.SafeRegisterHook("QOL14.FriskEnd", FRISK_END_HOOKS, nil, function(self_ctx)
    on_frisk_or_search_end("frisk", self_ctx)
  end)
  UEBridge.SafeRegisterHook("QOL14.SearchNpcEnd", SEARCH_NPC_END_HOOKS, nil, function(self_ctx)
    on_frisk_or_search_end("search", self_ctx)
  end)

  -- Reset notebook on new map/world load cleanly.
  UEBridge.SafeRegisterHook("QOL14.ClientRestart", CLIENT_RESTART_HOOKS, nil, function()
    local pc = UEBridge.GetLocalPlayerController()
    local ok_w, w = UEBridge.IsValidObject(pc) and UEBridge.SafeInvoke(pc, "GetWorld") or false, nil
    local wname = (ok_w and UEBridge.IsValidObject(w)) and UEBridge.GetFullNameSafe(w) or ""
    if wname ~= "" and last_world_name ~= nil and last_world_name ~= wname then
      state = PatrolRules.create_npc_notebook_state()
      cached_wheel_layer = nil
      cached_radial_stack = nil
      cached_info_panel = nil
      cached_intuition_widget = nil
      last_interacted_npc = nil
      last_interacted_npc_id = nil
    end
    if wname ~= "" then
      last_world_name = wname
    end
  end)
end

return NpcNotebook
