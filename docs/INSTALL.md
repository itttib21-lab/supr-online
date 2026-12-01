# Installation

Three pieces: **UE4SS** (mod loader), **this mod + bridge**, and **Radmin VPN**.
Everyone in the session installs UE4SS + the mod + the bridge. Only the host needs
to be reachable on the Radmin network (see [RADMIN_SETUP.md](RADMIN_SETUP.md)).

## 1. Install UE4SS for Supraland

Supraland is UE **4.26**, 64-bit, no anti-cheat — UE4SS works well.

1. Download the latest **UE4SS** release (the `UE4SS_vX.Y.Z.zip`, *not* the
   `zDEV` package) from the official UE4SS-RE/RE-UE4SS releases page.
2. Find your game's `Win64` folder, typically:
   ```
   ...\steamapps\common\Supraland\Supraland\Binaries\Win64\
   ```
   (the folder with `Supraland-Win64-Shipping.exe`).
3. Extract UE4SS so that `dwmapi.dll` sits next to the game exe and the `ue4ss`
   folder (containing `UE4SS.dll` and `Mods`) is created there. Layout:
   ```
   Win64/
     Supraland-Win64-Shipping.exe
     dwmapi.dll                 <- UE4SS proxy
     ue4ss/
       UE4SS.dll
       UE4SS-settings.ini
       Mods/
   ```
   (Older UE4SS 2.x puts `Mods/` directly in `Win64/`; the installer handles both.)
4. Launch the game once. A UE4SS console/log window should appear. If not, set
   `ConsoleEnabled = 1` and `GuiConsoleEnabled = 1` in `UE4SS-settings.ini`.

> Tip: enable the in-game console with the bundled `ConsoleEnablerMod` if you want
> to type `so.*` commands in the game console rather than the UE4SS window.

## 2. Install Supraland Online (mod + bridge)

From the project folder:

**Windows (recommended):**
```powershell
powershell -ExecutionPolicy Bypass -File install.ps1
```
Auto-detects Steam paths. If it can't find the game:
```powershell
powershell -ExecutionPolicy Bypass -File install.ps1 -GameDir "D:\SteamLibrary\steamapps\common\Supraland"
# or point straight at the Mods folder:
powershell -ExecutionPolicy Bypass -File install.ps1 -Ue4ssMods "...\Win64\ue4ss\Mods"
```

**Cross-platform / manual:**
```bash
python3 tools/install.py            # auto-detect
python3 tools/install.py --ue4ss-mods "/path/to/Win64/ue4ss/Mods"
```

The installer copies `mod/SupralandOnline` into `Mods/`, puts the `bridge/` inside
it, and enables the mod (`mods.txt` + `enabled.txt`).

### Bridge runtime

The bridge needs a standalone **Lua 5.4 + LuaSocket**:

- **Windows:** `install.ps1` builds it automatically if you have **Visual Studio
  Build Tools (C++ workload)** or **MSYS2 MinGW-w64**. To build manually:
  ```powershell
  powershell -ExecutionPolicy Bypass -File tools\build_bridge_windows.ps1
  ```
  No compiler? Download a prebuilt `bridge-runtime-win64.zip` from the project's
  **Releases** and unzip it into `Mods\SupralandOnline\bridge\runtime\` so you have
  `runtime\lua.exe`, `runtime\lua54.dll`, `runtime\socket\core.dll`,
  `runtime\mime\core.dll`.
- **Linux/macOS (dev / Proton):** `bridge/run_bridge.sh` builds and uses
  `.toolchain/` automatically (`make toolchain`).

## 3. Radmin VPN

See [RADMIN_SETUP.md](RADMIN_SETUP.md). Everyone joins the same Radmin network;
note the host's `26.x.x.x` IP.

## 4. Play

1. Start the bridge: `Mods\SupralandOnline\bridge\run_bridge.bat` (leave open).
2. Launch Supraland and **load your save** (be in the world).
3. In the UE4SS console (or in-game console):
   - Host: `so.host` or **F7**
   - Friend: `so.join 26.x.x.x` (host's Radmin IP) or **F8**
4. `so.status` / **F10** shows players, world entity count, shared coins, ping.

## 5. Calibrate (one-time, per game version)

The world/progression bindings ship with sensible defaults but Supraland's exact
class/property names vary. See [CALIBRATION.md](CALIBRATION.md):
`so.dumpactors`, `so.inspect <name>`, `so.dumpplayer`, then edit
`Scripts/game/bindings.lua`.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `so.host` says "Bridge not running" | Start `run_bridge.bat`; keep it open. |
| Bridge: "LuaSocket not found" | Build/download the runtime (step 2). |
| Friend can't connect | Same Radmin network? Correct `26.x.x.x` IP? Allow the bridge through Windows Firewall (see RADMIN_SETUP). |
| No console | `ConsoleEnabled=1`, `GuiConsoleEnabled=1` in `UE4SS-settings.ini`. |
| World objects don't sync | Calibrate `bindings.lua` (CALIBRATION.md). |
| Avatars invisible | Some builds restrict spawning; set `spawn_avatars=false` or see LIMITATIONS.md. |
| Mod not loaded | Check `mods.txt` has `SupralandOnline : 1` and `enabled.txt` exists. |

## Uninstall

Delete `Mods/SupralandOnline/`, remove its `mods.txt` line, and close the bridge.
Your saves are untouched (the mod does not write save files).