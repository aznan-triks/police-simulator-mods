# Police Simulator: Patrol Officers — Open-Source Mods

Open-source UE4SS Lua mods for *Police Simulator: Patrol Officers* (`Boston`, Unreal Engine 4.27, verified on build `22.3.3-rc1`).

## Mods

- **[`patrol-fix-qol/`](patrol-fix-qol/README.md)** — **PatrolFixAndQoL** (`v0.4.9`): all-in-one bugfix and quality-of-life mod (Solo & Coop, zero custom hotkeys, modular `config.ini`).

## Requirements

- PC version of *Police Simulator: Patrol Officers*
- **RE-UE4SS v4.0.0** installed in `Boston\Binaries\Win64\` via the `dwmapi.dll` proxy (do not overwrite `version.dll`)

## Quick Install

1. Copy `patrol-fix-qol/` as `PatrolFixAndQoL/` into `Boston\Binaries\Win64\ue4ss\Mods\PatrolFixAndQoL\`.
2. Add `PatrolFixAndQoL : 1` to `Boston\Binaries\Win64\ue4ss\Mods\mods.txt`.
3. Customize `config.ini` if needed and launch the game.

## Project Layout & Contributing

- `patrol-fix-qol/Scripts/main.lua` — UE4SS entry point.
- `patrol-fix-qol/src/Logic/` — Pure Lua rules and INI parser (zero engine dependencies).
- `patrol-fix-qol/src/Hooks/` — UE4SS hooks using verified game symbols only (zero `ReceiveTick` hooks, zero `FindAllOf` scans).
- `patrol-fix-qol/config.ini` — Player-editable settings for every module.
- `patrol-fix-qol/NEXUS_DESCRIPTION.bbcode` — Ready-to-paste Nexus Mods description.

No compilation step is required: edit Lua files directly and reload in UE4SS or restart the game. Pull requests and bug reports are welcome.

## License

MIT — see [`LICENSE`](LICENSE).
