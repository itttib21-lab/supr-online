#!/usr/bin/env python3
"""
Supraland Online installer (cross-platform).

Copies the UE4SS mod + companion bridge into your Supraland UE4SS Mods folder,
enables the mod, and (on Linux/macOS) builds the bridge runtime. On Windows it
builds the runtime if a compiler is present, otherwise prints instructions.

Usage:
    python3 tools/install.py [--game-dir PATH] [--ue4ss-mods PATH] [--no-runtime]

If --game-dir is omitted, common Steam install locations are searched.
"""
import argparse
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MOD_SRC = ROOT / "mod" / "SupralandOnline"
BRIDGE_SRC = ROOT / "bridge"

STEAM_CANDIDATES = [
    # Windows
    r"C:\Program Files (x86)\Steam\steamapps\common\Supraland",
    r"C:\Program Files\Steam\steamapps\common\Supraland",
    r"D:\SteamLibrary\steamapps\common\Supraland",
    r"D:\Steam\steamapps\common\Supraland",
    r"E:\SteamLibrary\steamapps\common\Supraland",
    # Linux / Proton
    str(Path.home() / ".steam/steam/steamapps/common/Supraland"),
    str(Path.home() / ".local/share/Steam/steamapps/common/Supraland"),
]


def find_game_dir():
    for c in STEAM_CANDIDATES:
        if Path(c).is_dir():
            return Path(c)
    return None


def find_binaries(game_dir: Path):
    # UE4 layout: <Game>/Supraland/Binaries/Win64 or <Game>/Binaries/Win64
    for sub in ["Supraland/Binaries/Win64", "Binaries/Win64"]:
        p = game_dir / sub
        if p.is_dir():
            return p
    # search
    for p in game_dir.rglob("Win64"):
        if p.is_dir() and (p.parent.name == "Binaries"):
            return p
    return None


def find_ue4ss_mods(binaries: Path):
    for cand in [binaries / "ue4ss" / "Mods", binaries / "Mods"]:
        if cand.is_dir():
            return cand
    return None


def copy_tree(src: Path, dst: Path):
    dst.mkdir(parents=True, exist_ok=True)
    for item in src.iterdir():
        if item.name in ("ipc", "runtime", "__pycache__"):
            continue
        target = dst / item.name
        if item.is_dir():
            copy_tree(item, target)
        else:
            shutil.copy2(item, target)


def enable_mod(mods_dir: Path):
    mods_txt = mods_dir / "mods.txt"
    line = "SupralandOnline : 1"
    existing = []
    if mods_txt.exists():
        existing = mods_txt.read_text(encoding="utf-8", errors="ignore").splitlines()
    out, found = [], False
    for ln in existing:
        if ln.strip().lower().startswith("supralandonline"):
            out.append(line); found = True
        else:
            out.append(ln)
    if not found:
        out.append(line)
    mods_txt.write_text("\n".join(out) + "\n", encoding="utf-8")
    # enabled.txt makes drop-in installs work even without mods.txt entries.
    (mods_dir / "SupralandOnline" / "enabled.txt").write_text("", encoding="utf-8")


def build_runtime():
    if sys.platform == "win32":
        ps = ROOT / "tools" / "build_bridge_windows.ps1"
        print("Building Windows bridge runtime (requires MSVC or MinGW)...")
        try:
            subprocess.run(["powershell", "-ExecutionPolicy", "Bypass", "-File", str(ps)], check=True)
            return True
        except Exception as e:
            print(f"  Could not build runtime automatically: {e}")
            print("  Install Visual Studio Build Tools (C++) or MSYS2 MinGW-w64, then run:")
            print(f"    powershell -ExecutionPolicy Bypass -File {ps}")
            print("  Or download a prebuilt runtime from the project's Releases and unzip")
            print("  it into bridge/runtime/.")
            return False
    else:
        print("Building Linux/macOS bridge runtime...")
        subprocess.run(["bash", str(ROOT / "tools" / "build_toolchain.sh")], check=True)
        return True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--game-dir")
    ap.add_argument("--ue4ss-mods")
    ap.add_argument("--no-runtime", action="store_true")
    args = ap.parse_args()

    print("=== Supraland Online installer ===")
    mods_dir = None
    if args.ue4ss_mods:
        mods_dir = Path(args.ue4ss_mods)
    else:
        game = Path(args.game_dir) if args.game_dir else find_game_dir()
        if not game:
            print("Could not auto-detect Supraland. Re-run with --game-dir <path> or --ue4ss-mods <path>.")
            print("UE4SS must already be installed for Supraland (see docs/INSTALL.md).")
            sys.exit(1)
        print(f"Game dir: {game}")
        binaries = find_binaries(game)
        if not binaries:
            print(f"Could not find Binaries/Win64 under {game}. Pass --ue4ss-mods explicitly.")
            sys.exit(1)
        mods_dir = find_ue4ss_mods(binaries)
        if not mods_dir:
            print(f"UE4SS Mods folder not found under {binaries}.")
            print("Install UE4SS first (docs/INSTALL.md), or pass --ue4ss-mods <path>.")
            sys.exit(1)

    print(f"UE4SS Mods dir: {mods_dir}")
    dest = mods_dir / "SupralandOnline"
    print(f"Installing mod -> {dest}")
    copy_tree(MOD_SRC, dest)
    print(f"Installing bridge -> {dest / 'bridge'}")
    copy_tree(BRIDGE_SRC, dest / "bridge")
    enable_mod(mods_dir)
    print("Mod enabled (mods.txt + enabled.txt).")

    if not args.no_runtime:
        # Build runtime in the repo, then copy into the installed bridge.
        ok = build_runtime()
        if ok:
            rt_src = ROOT / "bridge" / "runtime"
            if sys.platform != "win32":
                # On Linux the runtime is the .toolchain; the launcher uses it directly.
                print("Linux/macOS: run_bridge.sh uses the .toolchain runtime automatically.")
            elif rt_src.is_dir():
                shutil.copytree(rt_src, dest / "bridge" / "runtime", dirs_exist_ok=True)
                print("Bridge runtime copied into installed mod.")

    print("\n=== Done ===")
    print("Next steps:")
    print("  1. Set up Radmin VPN with your friends (docs/RADMIN_SETUP.md).")
    print("  2. Start the bridge: run_bridge.bat (Windows) or run_bridge.sh.")
    print("  3. Launch Supraland, load your save, then in the UE4SS console:")
    print("       so.host           (to host)   or   so.join <friend-Radmin-IP>")
    print("  Keybinds: F7 host, F8 join, F9 leave, F10 status.")


if __name__ == "__main__":
    main()