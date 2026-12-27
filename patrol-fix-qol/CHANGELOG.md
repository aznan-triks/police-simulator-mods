<!-- changelog: en -->
# Changelog — PatrolFixAndQoL

## [0.4.9] - 2026-12-27 — Deep binary & real Lua VM audit: 7 silent hook/owner fixes (0 missing symbols)

### Fixed

**Plain** :
- Fixed patrol spotlights and Matrix Sign preservation so they hook and update the real light and Matrix components instead of failing silently.
- Fixed holding cell unlocking to run before the precinct spawns decorative prisoners, and fixed pulled-over cars using the real traffic config.
- Stopped the citizen notepad from showing a previous person's notes when opening the wheel on a car, trunk, or parking meter.
- Fixed level-streaming checks, duplicate open-warrant detection, and wanted-vehicle lookup during accidents with 100% binary-verified owners.

**Technical** :
- Retargeted `vehicle_lights_qol.lua` to `VehicleLightComponent` (`GetVehicleLightComponent`) and `PatrolVehicleMatrixSignComponent`.
- Retargeted `patrol_zone.lua` pull-over look-ahead to `PsTrafficDirectorConfig` and `precinct_door_fix.lua` to `HoldingCellsComponent:HandleGameFlowStateChanged`.
- Fixed `loading_guard.lua` (`IsWorldBusyWithLevelStreaming`), `suspect_fix.lua` (`OnRep_WantedNpc`+`GA_Demand_ID_C`), and `accident_fixes.lua` (`FindWantedEntry`).
- Fixed `npc_notebook.lua` non-NPC radial target guard and enabled real Lua VM tests (`lupa`) inside `test_patrol_fix_qol.py`.

## [0.4.8] - 2026-12-27 — Shift End Report reveal fix, all holding cells usable & wanted status preserved in accidents

### Fixed

**Plain** :
- Fixed the Coop Shift End Report showing `0 SP / 0 CP / 0 XP` and a blank table by resyncing when report data arrives and forcing summary/scores to reveal.
- Made all precinct holding cells usable by stopping decorative ambient NPCs from blocking half the cells and unlocking empty cell interactions.
- Preserved original wanted/stolen vehicle and open-warrant driver status when a suspect gets involved in a traffic accident.

**Technical** :
- Upgraded `shift_fixes.lua` (`SHF-08b`): hooked `Client_NotifyReceivedShiftEndReport`, read `BP_GameState` + `ShiftSystemComponent`, revealed rows/scores.
- Delayed `dialogue_skip_fix.lua` shift report skip to `4000ms` and invoked `PlaySetEntered`/`SetEncounterListEntered`/`PlayScoreEntered`.
- Upgraded `precinct_door_fix.lua` (`CELL-01`): zeroed `DA_HoldingCellBalancing.NpcSpawnChance`, cleared ambient cells (`ClearCell`), kept player cells safe.
- Upgraded `accident_fixes.lua` (`ACC-07`/`WNT-02`): preserved `bIsReportedStolen`/`bHasOpenWarrant` across `HandleTrafficVehicleAccidentStateChanged`.

## [0.4.7] - 2026-12-27 — Patrol-zone fix, VehicleSearch repair, lights QoL, trunk (0) & drug/warrant guards

### Fixed

**Plain** :
- Extended real patrol-zone jurisdiction buffers and tightened traffic-stop pull-over look-ahead so vehicles stay inside your patrol district.
- Fixed one-click full vehicle search (`VehicleSearch`) so searching any single door/trunk cleanly searches all remaining compartments without glitching.
- Kept patrol car spotlights and the Matrix Sign turned on when exiting the cruiser, boosted night flashlight/spotlights, and fixed trunk tools stuck at `(0)`.
- Guarded Fentanyl `-10 CP` and Heroin+DUI `-7 CP` penalties (plus optional `NoConductPointLoss`), held suspects on van arrival, and deduped twin warrants.

**Technical** :
- Upgraded `patrol_zone.lua` (`AI-01b`/`TRF-04`) on `PlayerJurisdictionBalancingData`, `PlayerJurisdictionGameService`, and `PullOverInstigatorComponent`.
- Fixed `vehicle_search.lua` (`QOL-01b`): unpacked `ExplainedAbilityJustification`, removed component hook hijack, restored slot state, default `instant`.
- Added `vehicle_lights_qol.lua` (`VEH-01`/`VEH-02`) and `trunk_equipment_fix.lua` (`INV-01` `PlayerAttributeSet` recovery on `GA_Tool_CarryBigTool_C`).
- Upgraded `cp_guard.lua` (`ARR-05`/`ARR-05b`/`QOL-23`) and `suspect_fix.lua` (`AI-07b` `IsHandcuffed`, `AI-08` `StopMovementImmediately`, `WNT-01` persona dedup).

## [0.4.6] - 2026-12-27 — Cancel active interactions cleanly on native Escape

### Added

**Plain** :
- Pressing Escape during an interaction (Demand ID/Papers, DUI, search, interview, report, greet) now cancels it cleanly instead of opening Pause.
- Pressing Escape again opens the Pause menu normally, and Pause -> Unstuck also cancels any stalled interaction.

**Technical** :
- Added `action_cancel.lua` (`QOL-15`, `ClientSafe`) intercepting `GA_OpenPauseMenu_C` when a tracked local interaction or `WBP_DocumentHud_C` is active.
- Tears down via `HandleHideDocuments`, `Ps_CancelInteraction`, `EndConversation`, `K2_CancelAbility`, `Ps_SkipCurrentDialogue`, and `Montage_Stop`.

## [0.4.5] - 2026-12-27 — NPC dialogue notepad, real Skip & escort sprint fixes, and vehicle entry guard

### Added

**Plain** :
- Added an auto-updated citizen notepad (`NpcNotebook`) on the right of the dialogue wheel remembering clues you discovered (ID, warrant, DUI, intuition).
- Fixed the Skip / Passer button so it stops voiceovers, clears dialogue timers, and finishes talking animations immediately.
- Fixed sprinting while escorting on live gameplay instances and added automatic + Pause-Unstuck recovery if vehicle entry locks up.

**Technical** :
- Added `npc_notebook.lua` (`QOL-14`, `ClientSafe`) rendering into `WBP_RadialMenuToolTipPanel` from `WBP_Intuition_C`, `WBP_DocumentHud_C`, history, and DUI/frisk.
- Rewrote `dialogue_skip_fix.lua` capture (`StartDialogueLineTimer`, `CurrentlyPlayingDialogueVOs` `AudioComponent:Stop()`, `Ps_SkipCurrentDialogue`) with INFO logs.
- Fixed `movement_qol.lua` via `RemoveGameplayTag` on CDO + live `GA_Sprint_C`, capped vehicle enter/exit rate (`1.0` default), and added `VEH-00` entry recovery.

## [0.4.4] - 2026-12-26 — Cursor/menu arbiter, hardened infinite loading guard & Coop authority safety

### Fixed

**Plain** :
- Stopped the mouse cursor from disappearing while using the Map, Shift Selection, or Menus during loading-screen or input recovery.
- Hardened infinite loading screen recovery with bounded retries, clearer diagnostics, and native client-hide fallbacks.
- Protected Coop Guests from accidental local-only server mutations and prevented Pause -> Unstuck from triggering unrelated skips or shift-ends.

**Technical** :
- Added `UEBridge.GetMenuController`, `UEBridge.IsGameMenuOpen`, `UEBridge.CanTouchInputMode`, `UEBridge.HasServerAuthority`, and `SafeInvoke` error messages.
- Upgraded `LoadingScreenGuard` (`MaxAutoRetries = 3`, `RequestHideLoadingScreenFor`, `OnLoadingScreenHideForClient`, spinner allowlist, conditional cursor reset).
- Restored `Montage_SetPlayRate` to `1.0`, delayed report skip to `2600 ms`, scoped `VehicleSearch` batches per vehicle, and fixed `StatusIndicator` `widget == nil`.

## [0.4.3] - 2026-12-26 — Coop Shift End Report resync, shift-end unlock & live widget audit fixes

### Fixed

**Plain** :
- Fixed stuck Coop shift endings and empty Shift End Reports (`0 SP` / `0 CP` / `0 XP`, missing summary) by resyncing view data and keeping Leave unlocked.
- Fixed dialogue Skip animation fast-forward (`Mesh`/`BodyMesh` -> `GetAnimInstance` -> `GetCurrentActiveMontage`) and live HUD widget discovery across layers.
- Hardened Coop encounter point sharing and escort-sprint tag stripping for real UE4SS `TArray` mutation.

**Technical** :
- Called `Server_RequestToEndShift` on `PsPlayerState`, added `WBP_WritingReports_App_C` `EnableLeaveButton`/`ContinueToShiftSelection` and `SetViewData` resync.
- Switched `DialogueSkipFix` shift-report fast-skip to native `WBP_WritingReports_App_C:SkipAnimation` after `1400ms` and fixed `UAnimInstance` montage lookup.
- Added `UEBridge.FindLiveWidget` (layer child + `GetAllWidgetsOfClass`) and `TArray:ForEach` in `movement_qol.lua`.

## [0.4.2] - 2026-12-26 — Distance-free Coop point sharing and sprinting while escorting

### Added

**Plain** :
- Shared Coop encounter and shift points between both partners regardless of distance (`[CoopSyncFix] SharePointsAtAnyDistance = true`).
- Allowed sprinting with the normal Sprint key while escorting a suspect (`[MovementQoL] AllowSprintWhileEscorting = true`), with the escorted NPC keeping pace.

**Technical** :
- Expanded `DA_EncounterCategoryData` (`AutoLeaveDistance`/`AutoJoinDistance`) and joined Coop players via `EncounterReportComponent`.
- Neutralized `Player.State.Escorting` in `GA_Sprint_C.ActivationBlockedTags` and synced `EscortedNpc` `MaxWalkSpeed` during sprint in `movement_qol.lua`.

## [0.4.1] - 2026-12-26 — Live runtime widget filtering and instant deferred hook attachment

### Fixed

**Plain** :
- Fixed the loaded badge, first-person minimap, and dialogue Skip prompt accidentally targeting inactive Blueprint widget templates instead of the live HUD.
- Sped up hook attachment on level load so all driving HUD, minimap, and Skip hooks attach within seconds instead of taking two minutes.

**Technical** :
- Added `UEBridge.IsLiveRuntimeObject` rejecting `Default__` and `_C:WidgetTree.` archetypes across `FindFirstCached`, `SafeNotifyOnNewObject`, and HUD modules.
- Rebalanced `UEBridge` retries (40 attaches / 2 misses per tick) and added `RetainerBox` + `OnInitialized` hooks in `DrivingHudQoL`.
- Preserved live `StatusIndicator` widget references across same-world `ClientRestart` transitions.

## [0.4.0] - 2026-12-26 — 100% native game integrations (zero hotkeys) & unlocked Coop peer mode

### Changed

**Plain** :
- Removed all custom keyboard shortcuts and replaced them with native game integrations (Pause Menu Unstuck button, Focus Mode, terminal, and automatic triggers).
- Unlocked all modules in Coop for Guests by default when both players run the mod (`[Multiplayer] BothPlayersHaveMod = true`).
- Removed hotkey-only modules (`BackupHotkeys` and `CuffedDUI`); minimap now auto-hides in on-foot Focus Mode and Shift End Report auto-skips on open.

**Technical** :
- Removed `RegisterSafeKeyBind`/`RegisterKeyBind` from `ue_bridge.lua` and added `RegisterNativeUnstuckHandler` hooked to `WBP_MainMenu_C:UnstuckPlayer`.
- Added `[Multiplayer] BothPlayersHaveMod = true` in `config_parser.lua` and `UEBridge.CanRunModule`, removing hardcoded `role ~= "Guest"` locks in hooks.
- Wired `DrivingHudQoL` to `GA_Tool_FocusMode_Aiming_C`, `DialogueSkipFix` to `WBP_ShiftEndReport_C`, and `AccidentFixes` to `GA_GiveAccidentReport_C`.

## [0.3.6] - 2026-12-26 — First-person minimap & speedometer, quick minimap toggle, faster car entry/exit, and Taser CP guard

### Added

**Plain** :
- Kept the HUD minimap and speedometer visible while driving in First-Person view (driver, codriver, and DashCam).
- Added a `Ctrl+M` shortcut to hide/show the minimap on demand (for crime scene clues) and an optional vehicle camera auto-recenter toggle.
- Sped up patrol car enter/exit animations (1.5x by default, configurable) and guarded against split-second surrender Taser CP penalties.

**Technical** :
- Added `[DrivingHudQoL]` (`driving_hud_qol.lua`, `QOL-12`, `ClientSafe`) hooking `WBP_Minimap_ThirdPerson_C`, `WBP_Speedometer_C`, and car camera components.
- Extended `[MovementQoL]` (`QOL-04`) to scale `FastEnterExitVehicleBalancingData` (`FastEnterVehiclePlayRate` / `FastExitVehiclePlayRate`).
- Extended `[ConductPointsGuard]` (`CP-06`) with `GA_Tool_TaserGun_Shooting_C:K2_ActivateAbility` split-second surrender grace (`GuardTaserLastSecondSurrender`).

## [0.3.5] - 2026-12-26 — Infinite loading guard, responsive Skip, working full vehicle search, and dead-hook fixes

### Fixed

**Plain** :
- Added automatic and manual (`Ctrl+F4`) escape from infinite loading screens and stuck Coop join waits.
- Made the Skip / Passer action respond immediately in dialogues and added `Shift+F4` to skip slow shift-end report animations.
- Fixed one-click full vehicle search so all compartments actually chain and register evidence properly.
- Repaired 15+ Blueprint hooks across input, shift resume, Quick Repair, Conduct Points, and suspect modules.

**Technical** :
- Added `[LoadingScreenGuard]` (`loading_guard.lua`, `SHF-07`/`MP-05`) targeting `LoadingScreenSubsystem`, `PsSessionSubsystem`, and `WBP_AsyncWaitPopup_C`.
- Added `[DialogueSkipFix]` (`dialogue_skip_fix.lua`, `QOL-11`) for `BP_DialogueManager_C`, `HandleTrySkippingDialogueLine`, and `WBP_ShiftEndReport_C`.
- Fixed `vehicle_search.lua` (`QOL-01`) on `GA_SearchNpv_Base_C:GatherEvidence`, `SearchAndGetInventorySlot`, and numeric `EAbilityJustification`.
- Fixed verified ExportMap/C++ hooks in `input_fix`, `shift_fixes`, `quick_repair_guard`, `coop_sync_fix`, `cp_guard`, `accident_fixes`, and `suspect_fix`.

## [0.3.4] - 2026-12-26 — Severe freeze and Coop Guest stutter fix

### Fixed

**Plain** :
- Eliminated heavy periodic freezes and Coop Guest stuttering during gameplay.
- Reduced background overhead near district borders, around precinct doors, and when pedestrians stream in during multiplayer.

**Technical** :
- Bounded `UEBridge` deferred hook retries to 4 hooks per tick and 2 attempts per world load (reset on `ClientRestart`).
- Captured local `PlayerController` on `ClientRestart`, cached authority (2s) and `FindFirstCached` misses (5s), and removed `UEHelpers` `FindAllOf` hot paths.
- Filtered `CoopSyncFix` `OnRep_IsRepresentingNpc` timers, distance-gated `PrecinctDoorFix`, throttled `PatrolZone` to 4 Hz, and added `InputFix` idle no-op.

## [0.3.3] - 2026-12-26 — UE4SS v4.0.0 crash fix and permanent in-game loaded indicator

### Fixed

**Plain** :
- Fixed a crash after ~1 minute of play caused by unsafe background timers in UE4SS v4.0.0.
- Added a permanent in-game loaded indicator (Main Menu version stamp and HUD corner badge, configurable in `config.ini`).

**Technical** :
- Replaced all `LoopAsync` and `ExecuteWithDelay` calls in `ue_bridge.lua` with a single `LoopInGameThreadWithDelay` scheduler and `ExecuteInGameThreadWithDelay`.
- Added `ClearAllDelayedActions`/`CancelDelayedAction` cleanup on `Shutdown()` and defensive `self_ctx` nil guards in `accident_fixes.lua` and `cp_guard.lua`.
- Added `StatusIndicator` (`QOL-10`, `ClientSafe`) stamping `WBP_ProjectVersionText_C` and displaying a `HitTestInvisible` badge on `WBP_AppDevInfo_C`.

## [0.3.2] - 2026-12-25 — Coop replication fixes (MP-04, MP-03 BackgroundCheck/ALPR, MP-02 Fire/Ragdoll)

### Fixed

**Plain** :
- Improved Coop precinct doors to trigger interior level streaming safely when missing and resync Border DLC inspection doors and boom barriers.
- Fixed Coop Background Checks and Police Computer showing empty or stale entries by syncing history relevancy automatically between Host and Guest.
- Added Coop Guest resyncs for patrol car ALPR activation, invisible burning-car fires, and suspects disappearing after Taser ragdoll.

**Technical** :
- Fixed [PrecinctDoorFix] (MP-04) by removing invalid symbols on BP_AutoOpenDoor_Precinct_C, hooking BP_Precinct_C streaming, and adding Border DLC resyncs.
- Added [CoopSyncFix] (MP-03a/b, MP-02a/b, Hybrid) for EncounterEntityHistory, PatrolVehicleALPR, ExtinguishableFire, and RagdollComponent (309/309 verified).

## [0.3.1] - 2026-12-25 — Accidents, callout filter, backup hotkeys, shift QoL, and opt-in Cuffed DUI

### Added

**Plain** :
- Added officer-tow fallback for stuck crashed trucks, optional winch reach multiplier, and Ctrl+F3 accident report rescue after towing.
- Added penalty-free radio callout category filtering (all categories enabled by default to stay 100% vanilla until customized).
- Added direct backup hotkeys (Alt+F1 Tow Truck, Alt+F2 Arrest Transport, Alt+F3 Ambulance), shift duration/car fixes, and opt-in Cuffed DUI.

**Technical** :
- Added [AccidentFixes] (ACC-01/02), [CalloutFilter] (QOL-07), [BackupHotkeys] (QOL-09), [ShiftQoL] (SHF-03/06), and opt-in [CuffedDUI] (ARR-02/QOL-06).
- Verified 242/242 binary symbols against Boston-Win64-Shipping.exe and NameMaps (0 missing), with zero FindAllOf scans and Host/Guest authority guards.

## [0.3.0] - 2026-12-25 — Coop precinct doors, Quick Repair guard, and extended CP exemptions

### Added

**Plain** :
- Added safe Coop precinct door recovery (Shift+F11) that only opens doors after interior levels finish loading.
- Added Pause menu deadlock protection during patrol car Quick Repair so opening Pause no longer freezes controls.
- Expanded Conduct Point guards for self-defense driver vehicles, legal drug searches, open warrants, stolen IDs, accident DUI tests, and stolen cars.

**Technical** :
- Added [PrecinctDoorFix] (MP-04, Hybrid) with fail-closed WaitForLevels/AreAllRequiredLevelsLoaded checks and Shift+F11 manual unstuck.
- Added [QuickRepairGuard] (INP-03, ClientSafe) canceling GA_OpenPauseMenu during Quick Repair and releasing stuck DrivingLock/bLockedInteraction.
- Extended [ConductPointsGuard] (ARR-03/04, CP-02..05) with GetDriverOfVehicle links and OpenWarant/Heroin/StolenID/StolenCar/DUI hooks (202/202 verified).

## [0.2.1] - 2026-12-25 — Gameplay safety and verified symbols

### Fixed

**Plain** :
- Automatic backup-vehicle recovery and stuck-detain resets are now opt-in so normal rescues and citizen stops are never interrupted.
- Manual backup unstuck now targets only the nearest stuck service vehicle nearby, and NPC reset only targets a nearby citizen.
- Sprint and escort speed multipliers now restore normal walking speed reliably without getting stuck.

**Technical** :
- Replaced all 12 unverified UHT calls with confirmed symbols from `Boston-Win64-Shipping.exe` and `.uasset` NameMaps (163/163 verified via `exe_symbol_check.py`).
- Upgraded `UEBridge.SafeRegisterHook` to native PostCallbacks, distinct per-class hook IDs, permanent `ClientRestart` cache reset, and HotReload deduplication.
- Fixed `GetLocalPlayerController` via `GameInstance.LocalPlayers`, teleport return checks, `MakeEffectContext()`, and `LiveProbe` v0.2.x targets.

## [0.2.0] - 2026-12-25 — UE4SS v4.0.0 compatibility and community modules

### Added

**Plain** :
- Added recovery for stuck backup units, unfair Conduct Point guards, optional sprint/escort speed multipliers, and stuck-suspect recovery.
- Moved all default shortcuts off `F6`-`F10` so popular mods and the Unreal console never conflict.

**Technical** :
- Added `[BackupUnstuck]`, `[ConductPointsGuard]`, `[MovementQoL]`, and `[SuspectFix]` modules with zero `FindAllOf` scans and Coop Host/Guest authority guards.
- Fixed UE4SS v4.0.0 compatibility (`UFunction` userdata `__call`, real `FName` conversion, integer delays, `Scripts/main.lua`) and fail-closed menu checks.

## [0.1.0] - 2026-12-25 — Initial release

### Added

**Plain** :
- Added fixes for frozen on-foot clicks, broken shift resume/endings, out-of-zone pursuits, fall-through-map recovery, and one-click full vehicle search.
- Added independent module toggles in `config.ini` and Coop Host/Guest separation verified against game build `22.3.3-rc1`.

**Technical** :
- Created modular `PatrolFixAndQoL` layout (`src/Logic/`, `src/Hooks/`, `Scripts/main.lua`, `tests/`, `regressions.json`) with `LiveProbe` diagnostics.
