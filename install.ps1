<#
.SYNOPSIS
  Supraland Online installer for Windows.
.DESCRIPTION
  Detects your Supraland UE4SS install, copies the mod + companion bridge,
  enables the mod, and builds the bridge runtime (if a compiler is available).
.PARAMETER GameDir
  Path to the Supraland game folder (the one containing Supraland/Binaries/Win64).
.PARAMETER Ue4ssMods
  Direct path to the UE4SS Mods folder, if auto-detection fails.
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File install.ps1
  powershell -ExecutionPolicy Bypass -File install.ps1 -GameDir "D:\SteamLibrary\steamapps\common\Supraland"
#>
param(
  [string]$GameDir,
  [string]$Ue4ssMods,
  [switch]$NoRuntime
)
$ErrorActionPreference = "Stop"
$Root = $PSScriptRoot

function Find-GameDir {
  $candidates = @(
    "C:\Program Files (x86)\Steam\steamapps\common\Supraland",
    "C:\Program Files\Steam\steamapps\common\Supraland",
    "D:\SteamLibrary\steamapps\common\Supraland",
    "D:\Steam\steamapps\common\Supraland",
    "E:\SteamLibrary\steamapps\common\Supraland"
  )
  foreach ($c in $candidates) { if (Test-Path $c) { return $c } }
  return $null
}

function Find-Mods($game) {
  $bins = @("$game\Supraland\Binaries\Win64", "$game\Binaries\Win64")
  foreach ($b in $bins) {
    if (Test-Path $b) {
      foreach ($m in @("$b\ue4ss\Mods", "$b\Mods")) {
        if (Test-Path $m) { return $m }
      }
    }
  }
  return $null
}

Write-Host "=== Supraland Online installer (Windows) ===" -ForegroundColor Cyan
$mods = $Ue4ssMods
if (-not $mods) {
  if (-not $GameDir) { $GameDir = Find-GameDir }
  if (-not $GameDir) {
    Write-Error "Could not auto-detect Supraland. Re-run with -GameDir <path> or -Ue4ssMods <path>. Install UE4SS first (docs/INSTALL.md)."
    exit 1
  }
  Write-Host "Game dir: $GameDir"
  $mods = Find-Mods $GameDir
  if (-not $mods) { Write-Error "UE4SS Mods folder not found. Install UE4SS first, or pass -Ue4ssMods."; exit 1 }
}
Write-Host "UE4SS Mods dir: $mods"

$dest = Join-Path $mods "SupralandOnline"
Write-Host "Installing mod -> $dest"
Copy-Item -Recurse -Force (Join-Path $Root "mod\SupralandOnline\*") $dest
# Bridge goes inside the mod folder.
$bridgeDest = Join-Path $dest "bridge"
New-Item -ItemType Directory -Force -Path $bridgeDest | Out-Null
Copy-Item -Recurse -Force (Join-Path $Root "bridge\*") $bridgeDest

# Enable the mod.
$modsTxt = Join-Path $mods "mods.txt"
$lines = @()
if (Test-Path $modsTxt) { $lines = Get-Content $modsTxt }
$found = $false
$lines = $lines | ForEach-Object {
  if ($_ -match "^\s*SupralandOnline") { $found = $true; "SupralandOnline : 1" } else { $_ }
}
if (-not $found) { $lines += "SupralandOnline : 1" }
Set-Content -Path $modsTxt -Value $lines -Encoding UTF8
New-Item -ItemType File -Force -Path (Join-Path $dest "enabled.txt") | Out-Null
Write-Host "Mod enabled."

if (-not $NoRuntime) {
  $rt = Join-Path $Root "bridge\runtime"
  if (Test-Path (Join-Path $rt "lua.exe")) {
    Write-Host "Copying existing bridge runtime..."
    Copy-Item -Recurse -Force $rt $bridgeDest
  } else {
    Write-Host "Building bridge runtime..."
    try {
      & powershell -ExecutionPolicy Bypass -File (Join-Path $Root "tools\build_bridge_windows.ps1")
      Copy-Item -Recurse -Force (Join-Path $Root "bridge\runtime") $bridgeDest
    } catch {
      Write-Warning "Runtime build failed. Install VS Build Tools (C++) or MSYS2 MinGW-w64 and run tools\build_bridge_windows.ps1, or download a prebuilt runtime from Releases into bridge\runtime\."
    }
  }
}

Write-Host "`n=== Done ===" -ForegroundColor Green
Write-Host "1. Set up Radmin VPN with friends (docs\RADMIN_SETUP.md)."
Write-Host "2. Start the bridge: $bridgeDest\run_bridge.bat"
Write-Host "3. Launch Supraland, load your save, open the UE4SS console:"
Write-Host "     so.host          (host)   or   so.join <friend-Radmin-IP>"
Write-Host "   Keybinds: F7 host, F8 join, F9 leave, F10 status."