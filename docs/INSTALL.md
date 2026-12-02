# Installation

> 🇷🇺 Полный пошаговый гайд на русском (как поиграть с другом): [PLAY_GUIDE_RU.md](PLAY_GUIDE_RU.md).

Three pieces: **UE4SS** (mod loader), **this mod + bridge**, and **Radmin VPN**.
Everyone in the session installs UE4SS + the mod + the bridge. Only the host needs
to be reachable on the Radmin network (see [RADMIN_SETUP.md](RADMIN_SETUP.md)).

## ⭐ Easiest: one-click installer (Windows)

Download **`SupralandOnline-Setup.exe`** (from the repo's `installer/` folder or
the CI artifact / Releases) and double-click it:

1. It **finds Supraland automatically** (Steam / GOG / Epic). If not found, click
   **Обзор…** and pick the game folder.
2. Click **Установить**. It installs UE4SS (if missing), the mod, and the bridge
   with a **prebuilt network runtime** — no compiler, no manual steps. If an
   **older version** of the mod is already installed, the installer detects it
   and **automatically deletes the old mod folder** before installing the new
   one (обновление поверх старой версии — без ручного удаления).
3. It creates a desktop shortcut **«Supraland Online (мост)»** and enables the mod.
4. Launch the bridge (shortcut), then the game. Press **F6** to open the visible
   interface panel (status, players, ping, controls). Host: **F7** (`so.host`);
   friend: **F8** (`so.join <host-Radmin-IP>`). Press **F6** again to hide it.

Everyone playing runs the installer once. Then set up Radmin VPN
([RADMIN_SETUP.md](RADMIN_SETUP.md)) and play. The rest of this document covers
the manual method and troubleshooting.

> The installer downloads UE4SS from the official GitHub releases (or uses a
> local `UE4SS*.zip` placed next to the exe). It asks for admin rights only if the
> game folder needs them. It never touches your saves.

---

## Manual installation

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
3. Press **F6** (or `so.menu`) to open the **visible interface panel** — it shows
   session status, the player list, coins, ping, and a controls reference. Press
   **F6** again to hide it. If UMG is unavailable on your build it automatically
   falls back to on-screen text, so the status stays visible either way.
4. Start playing from the panel (or the UE4SS / in-game console):
   - Host: **F7** or `so.host`
   - Friend: **F8** or `so.join 26.x.x.x` (host's Radmin IP)
5. `so.status` / **F10** prints players, world entity count, shared coins, ping to
   the console; the F6 panel shows the same live.

## 5. Calibrate (one-time, per game version)

The world/progression bindings ship with sensible defaults but Supraland's exact
class/property names vary. See [CALIBRATION.md](CALIBRATION.md):
`so.dumpactors`, `so.inspect <name>`, `so.dumpplayer`, then edit
`Scripts/game/bindings.lua`.

## Troubleshooting

| Symptom | Fix |
|---|---|
| **`main.lua:214: attempt to index a nil value (global 'json')` — mod does not load** | A **0.7.8–0.7.9** bug: `so.setspawn` could leave an empty `spawn_point.json`, and the next startup aborted reading it (the json module was not required in main.lua). Fixed in **0.7.10** — re-run the installer. Manual workaround: delete `Mods\SupralandOnline\Scripts\spawn_point.json` and start the game, then re-pin the point with `so.setspawn`. |
| **Fatal error / crash when pressing F7 (or F8)** | Update to **0.7.3+** (re-run the installer). Two separate causes were fixed: 0.7.0–0.7.1 ran Lua on UE4SS's worker/async thread alongside the game thread (shared-state race) — 0.7.2 moved all logic to the game thread; then 0.7.0–0.7.2 enumerated actors via `GetAllActorsOfClass` + `TArray` iteration, which could read invalid memory and crash natively — 0.7.3 uses UE4SS-native `FindAllOf("Actor")`. If it still crashes, send `UE4SS.log`: the last `session step N/6 …` line pinpoints the failing step. |
| **FPS drops to ~0 / heavy lag after hosting (F7)** | Update to **0.7.5+** (re-run the installer). 0.7.4 rate-limited + budgeted the actor work and removed false-positive class patterns; 0.7.5 further cut file I/O (split `up_dyn`, skip-identical writes, incremental mailbox), skipped idle pose writes, cached bridge reads, and dropped the pump to 20 Hz. If still slow, raise `pump_interval_ms` (e.g. `so.set pump_interval_ms 66`), lower `world_poll_hz` / `dyn_sample_hz`, or set `spawn_avatars=false`. |
| **Occasional brief freezes / stutters while hosting** | Update to **0.7.6+** (re-run the installer). Before 0.7.6 the host re-walked every actor in one frame every ~20 s (world + dynamics), freezing a frame. 0.7.6 spreads that walk across frames (`scan_budget`) and throttles client index rescans. If a hitch remains, lower `so.set scan_budget 60`. |
| **Freeze specifically when moving the camera/mouse** | Update to **0.7.7+** (re-run the installer). Moving changes your transform, so the state file is written every tick; 0.7.7 replaced the Windows temp+rename write (which contended with the bridge reading it) with a direct write, cached actor classification, and removed synchronous client walks. If it still freezes, reproduce it and send `UE4SS.log` — the `pump perf: total …ms \| state … \| intents … \| cmds … \| apply …` line names the slow step. |
| **A friend joined but appeared far from the starting house** | Since **0.7.8** joiners are auto-teleported to the host's spawn point. For an exact spot: the host stands in the starting house and runs `so.setspawn` once (persisted, sent to every joiner). An already-connected friend can run `so.spawn`. Disable with `so.set join_teleport false`. |
| **Friend is in the main menu / "Load into the game world first"** | Since **0.7.9** `so.join` / F8 works from the menu: the mod opens the world map (`Map`) itself, waits for the character, then joins (watch `[auto-join]` lines in `UE4SS.log`). If the map does not open within ~45 s, set it explicitly — `so.set game_map Map` (Crash DLC: `Crash`) — or load a save manually and retry. Disable with `so.set auto_enter_world false`. |
| `world scan: 0 syncable actors` | Load a save (be in-world, not in the menu) and press F7 again. If still 0, run `so.dumpactors` and share the class list — the bindings need calibration for your game version (see `CALIBRATION.md`). |
| **Friend stuck at "Connecting..."** | Since **0.7.11** the mod reports the cause in-game after a few seconds: "Bridge is NOT running" → launch the «Supraland Online (мост)» desktop shortcut and keep it open (it connects automatically, or `so.join` again); "Can't reach the host" → the host must have pressed **F7** with its bridge running, the IP must be the host's Radmin address (**26.x.x.x**), and the firewall must allow TCP **27015** (run `Mods\SupralandOnline\allow_firewall.bat` as administrator, or re-run the installer which adds the rule). |
| `so.host` says "Bridge not running" | Start `run_bridge.bat`; keep it open. |
| Bridge: "LuaSocket not found" | Build/download the runtime (step 2). |
| Friend can't connect | Same Radmin network? Correct `26.x.x.x` IP? Allow the bridge through Windows Firewall (see RADMIN_SETUP). |
| No console | `ConsoleEnabled=1`, `GuiConsoleEnabled=1` in `UE4SS-settings.ini`. |
| `so.*` commands / F6–F11 do nothing | Use mod **0.6.0+** (0.4.0 had a console-command bug — re-run the installer, it auto-removes the old version). Be **in-world** (load a save) with the game window focused. In the UE4SS console both `so.host` and `so host` work. Check `UE4SS.log` for `commands + keybinds registered`. |
| F6 shows a tiny/blank box, no text | Update to **0.6.0+**: the UMG panel is the default and no longer rewrites the TextBlock font (which used to blank the text). If UMG is still empty on your build, set `config.ui.renderer="text"`. |
| No buttons in the F6 interface | By design — UE4SS can't wire per-widget mouse clicks from Lua, so the interface is **keyboard-driven**: F6 toggle, F7 host, F8 join, F9 leave, F10 status, **F11 rename** (also listed on screen). |
| Change nickname | Press **F11** (or `so.rename`) and type in-interface (Enter=ok, Esc=cancel), or `so.name <name>`. Applies on next host/join. |
| Prefer on-screen text over the UMG panel | Set `config.ui.renderer="text"` in `Scripts/config.lua`. |
| F6 interface doesn't appear | Be in-world (load a save). Check `UE4SS.log` for `interface renderer:`. Set `config.ui.show_on_start=true` to auto-open. |
| World objects don't sync | Calibrate `bindings.lua` (CALIBRATION.md). |
| Avatars invisible | Some builds restrict spawning; set `spawn_avatars=false` or see LIMITATIONS.md. |
| Mod not loaded | Check `mods.txt` has `SupralandOnline : 1` and `enabled.txt` exists. |

## Uninstall

Delete `Mods/SupralandOnline/`, remove its `mods.txt` line, and close the bridge.
Your saves are untouched (the mod does not write save files).