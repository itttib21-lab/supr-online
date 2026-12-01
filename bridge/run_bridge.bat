@echo off
REM ===========================================================================
REM  Supraland Online - companion bridge (Windows)
REM ===========================================================================
REM  Leave this window open while playing. Start it BEFORE hosting/joining.
REM  Requires bridge\runtime\lua.exe + LuaSocket (set up by install.ps1 or
REM  tools\build_bridge_windows.ps1). See docs\INSTALL.md.
REM ===========================================================================
setlocal
set HERE=%~dp0
set RUNTIME=%HERE%runtime
set IPC=%HERE%..\ipc

if not exist "%RUNTIME%\lua.exe" (
  echo [ERROR] Bridge runtime not found: %RUNTIME%\lua.exe
  echo Run install.ps1, or build it with tools\build_bridge_windows.ps1.
  echo See docs\INSTALL.md for details.
  pause
  exit /b 1
)

if not exist "%IPC%" mkdir "%IPC%"
echo Starting Supraland Online bridge. Leave this window open while playing.
echo IPC dir: %IPC%
"%RUNTIME%\lua.exe" "%HERE%bridge.lua" "%IPC%"
pause