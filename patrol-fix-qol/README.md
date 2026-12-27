> **[Experimental - under testing]** — v0.4.9 for *Police Simulator: Patrol Officers* (`22.3.3-rc1`, UE 4.27).

# PatrolFixAndQoL

**What it does:** An all-in-one bugfix and quality-of-life mod for *Police Simulator: Patrol Officers*. It fixes the most common Solo and Coop bugs (broken shift endings, empty Coop debrief screens, stuck precinct doors, vehicles leaving your patrol zone, tools stuck at `(0)` in the trunk, unfair Conduct Point penalties, blocked holding cells, infinite loading screens) and removes everyday friction (one-click full vehicle search, Escape to cancel actions, instant dialogue Skip, sprint while escorting, citizen clue notepad, spotlights/Matrix Sign staying on when you step out of the car).

**How to use:** Install **RE-UE4SS v4.0.0** (`dwmapi.dll` proxy), drop `PatrolFixAndQoL` into `Boston\Binaries\Win64\ue4ss\Mods\`, enable `PatrolFixAndQoL : 1` in `mods.txt`, and launch the game. Everything works through the game's normal controls and menus — **no custom hotkeys to learn**. Use the normal Pause Menu **Unstuck** button whenever you need manual recovery.

**Multiplayer:** Set up for Coop out of the box (`[Multiplayer] BothPlayersHaveMod = true`). If both players install the mod, nothing is locked behind the Host. Set `BothPlayersHaveMod = false` only if you join a Host who does not have it installed.

---

## What's Included

Every module can be toggled on or off in `config.ini`.

| Module | What it fixes or adds | Scope | Default |
|---|---|---|---|
| **OnFootInputFix** | Fixes mouse clicks stopping on foot after an interrupted greeting | Client | ON |
| **VehicleSearch** | Searches all remaining doors + trunk in one go when you do a justified search | Host | ON |
| **ShiftResumeFix** | Stops "Continue" from dropping you back at the end of your previous shift | Host | ON |
| **ShiftEndFix** | Unblocks stuck shift endings and fixes empty Coop Shift End Reports (`0 SP / 0 CP / 0 XP`) | Host / Client | ON |
| **ShiftQoL** | Fixes the shift duration selector resetting to 15 min and missing patrol cars in the garage | Hybrid | ON |
| **AccidentFixes** | Lets you tow crashed trucks, rescues broken accident reports after towing, and keeps wanted/stolen vehicle status after a crash | Host | ON |
| **CalloutFilter** | Lets you disable callout types you don't want without losing Conduct Points (all ON by default) | Host | ON |
| **PatrolZone** | Expands real patrol-zone buffers during pursuits/callouts and keeps traffic-stop pull-overs inside your district | Host | ON |
| **Unstuck** | Saves safe positions, catches fall-through-map glitches, and hooks the Pause Menu Unstuck button | Client | ON |
| **BackupUnstuck** | Unstucks stalled tow trucks, transport vans, and ambulances via Pause -> Unstuck (`AutoUnstuckStalledService = false` by default) | Host | ON |
| **ConductPointsGuard** | Blocks false CP losses (frisked weapons, Fentanyl `-10 CP`, Heroin+DUI `-7 CP`, warrants, stolen IDs/cars, post-release tow, Taser surrender); optional `NoConductPointLoss` | Host | ON |
| **PrecinctDoorFix** | Unlocks stuck Coop precinct doors (only once the interior is loaded), syncs Border DLC doors/barriers, and makes all precinct holding cells usable | Hybrid | ON |
| **CoopSyncFix** | Syncs Background Checks, ALPR, burning car fires, post-Taser ragdolls, and shares Coop points at any distance | Hybrid | ON |
| **QuickRepairGuard** | Stops the game from freezing if you press Pause during Quick Repair | Client | ON |
| **MovementQoL** | Lets you sprint while escorting a suspect, fixes stuck vehicle entry, and adds optional speed multipliers (`1.0` = vanilla) | Hybrid | ON |
| **SuspectFix** | Stops false "escaped" alerts on cuffed/handed-over suspects, stops suspects walking away from the transport van, deduplicates twin open-warrant personas (`AutoResetStuckDetain = false` by default) | Hybrid | ON |
| **LoadingScreenGuard** | Breaks out of infinite loading screens and stuck Coop join waits without hiding your cursor on menus | Client | ON |
| **DialogueSkipFix** | Makes the Skip button cut dialogue audio/animations right away and speeds up Shift End Reports | Client | ON |
| **DrivingHudQoL** | Keeps the minimap and speedometer visible in 1st-person driving and hides the minimap in Focus Mode | Client | ON |
| **NpcNotebook** | Shows a compact notepad on the right of the dialogue wheel listing only the clues you found on that citizen (zero spoilers) | Client | ON |
| **ActionCancel** | Press Escape to cleanly cancel an active action (ID check, DUI, search, interview, report) without opening Pause | Client | ON |
| **VehicleLightsQoL** | Keeps spotlights and the Matrix Sign on when you exit the patrol car, and boosts night flashlight/spotlight visibility | Hybrid | ON |
| **TrunkEquipmentFix** | Recovers Evidence Markers, Securing Poles, Cones, Flares, and Barriers if the trunk bug leaves them at `(0)` | Host | ON |
| **StatusIndicator** | Shows `PatrolFixAndQoL v0.4.9` on the Main Menu and in the HUD corner so you know the mod loaded | Client | ON |

---

## Installation

1. Close *Police Simulator: Patrol Officers*.
2. Install **RE-UE4SS v4.0.0** in `Boston\Binaries\Win64\` using the **`dwmapi.dll`** proxy (do not overwrite `version.dll` if you already have one).
3. Copy the `PatrolFixAndQoL` folder into:
   `Boston\Binaries\Win64\ue4ss\Mods\PatrolFixAndQoL\`
4. Open `Boston\Binaries\Win64\ue4ss\Mods\mods.txt` and add:
   `PatrolFixAndQoL : 1`
5. Start the game. You should see `PatrolFixAndQoL v0.4.9` on the Main Menu version line.

## Configuration

Edit `Boston\Binaries\Win64\ue4ss\Mods\PatrolFixAndQoL\config.ini`. Every section has plain comments and safe defaults. Two potentially intrusive auto-actions (`AutoUnstuckStalledService` and `AutoResetStuckDetain`) and sandbox `NoConductPointLoss` are `false` by default — turn them on if you want them.

## Compatibility

- Compatible with Steam Workshop liveries, ELS packs, and `.pak` mods.
- Does not touch original `.pak` files or `version.dll`.
- Pure Lua UE4SS mod: zero per-frame (`ReceiveTick`) hooks and zero `FindAllOf` scans.
