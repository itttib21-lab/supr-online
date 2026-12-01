# One-click Windows installer

`SupralandOnline-Setup.exe` is a self-contained GUI installer that:

1. **Auto-detects Supraland** — Steam (registry + `libraryfolders.vdf` across all
   libraries), plus GOG/Epic and common folders on every fixed drive. Manual
   folder picker as a fallback.
2. **Installs UE4SS** if missing — uses a local `UE4SS*.zip` next to the exe, or
   downloads UE4SS v3.0.1 from GitHub. Handles both flat and `ue4ss/` subfolder
   layouts.
3. **Extracts the mod + companion bridge** (with a **prebuilt Windows Lua 5.4 +
   LuaSocket runtime** — no compiler needed by the user) into the game's `Mods`
   folder.
4. **Enables the mod** (`mods.txt` + `enabled.txt`), turns on the UE4SS console,
   and creates a desktop shortcut to launch the bridge.
5. Requests **admin rights** (UAC) only when the game folder isn't writable.

The mod payload is embedded in the exe (self-extracting). UE4SS itself is fetched
at install time (or supplied locally), so the exe stays small.

## Run it

Double-click `SupralandOnline-Setup.exe` → **Установить**. Then launch the bridge
(desktop shortcut) and the game. See [`../docs/INSTALL.md`](../docs/INSTALL.md).

## Build it from source

From the repo root (Linux; needs `python3`, `gcc`, internet for PyPI):

```bash
bash tools/build_installer.sh
# -> installer/SupralandOnline-Setup.exe
```

The script:
- installs **Zig** (via the `ziglang` PyPI wheel) as a MinGW-w64 cross-compiler,
- cross-compiles the Windows bridge runtime (`tools/build_runtime_zig.sh`):
  `lua.exe`, `lua54.dll`, `socket/core.dll`, `mime/core.dll`,
- cross-compiles the GUI installer (`installer.c` + `sonet_logic.c`),
- packs the mod + bridge + runtime into a payload (`tools/make_payload.py`) and
  appends it with a `SONETPK1` trailer.

### Source layout

| File | Purpose |
|------|---------|
| `installer.c` | Win32 GUI + game detection + UE4SS install + orchestration |
| `sonet_logic.c/.h` | portable logic (VDF parse, paths, mods.txt/INI, payload) |
| `test_logic.c` | Linux unit tests for the portable logic (28 checks) |

### Tests

```bash
cd installer
gcc -O2 -o /tmp/test_logic test_logic.c sonet_logic.c
/tmp/test_logic ../installer/SupralandOnline-Setup.exe   # includes payload round-trip
```

The portable logic (game detection, VDF parsing, mods.txt/INI editing, and the
self-extraction) is unit-tested on Linux. The Win32 shell (registry, GUI,
download, PowerShell unzip) follows standard patterns; the embedded Windows
runtime's PE exports/imports are verified at build time.

## Notes

- UE4SS is MIT-licensed; it is downloaded from the official UE4SS-RE/RE-UE4SS
  releases, not redistributed inside this exe.
- The installer never modifies game save files.
- Antivirus may flag `dwmapi.dll` (the UE4SS proxy) — this is expected for UE4SS.