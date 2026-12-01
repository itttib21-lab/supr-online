<#
.SYNOPSIS
  Build the Windows bridge runtime: lua.exe + lua54.dll + LuaSocket (socket/core.dll,
  mime/core.dll) into bridge/runtime/.

.DESCRIPTION
  The companion bridge needs a standalone Lua 5.4 interpreter and LuaSocket. This
  script downloads the sources from GitHub and compiles them with MSVC (cl.exe)
  or MinGW (gcc), whichever is on PATH. Run it from a Developer PowerShell (MSVC)
  or a MinGW shell.

  Output layout (shared Lua runtime so the C modules resolve lua_* from lua54.dll):
    bridge/runtime/lua.exe
    bridge/runtime/lua54.dll
    bridge/runtime/socket/core.dll
    bridge/runtime/mime/core.dll

.NOTES
  If you have no compiler, install "Visual Studio Build Tools" (C++ workload) or
  MSYS2/MinGW-w64, or download a prebuilt runtime from the project's Releases.
#>
$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$TC = Join-Path $Root ".toolchain"
$Runtime = Join-Path $Root "bridge/runtime"
New-Item -ItemType Directory -Force -Path $TC, $Runtime, (Join-Path $Runtime "socket"), (Join-Path $Runtime "mime") | Out-Null

function Fetch($url, $out) {
  if (-not (Test-Path $out)) {
    Write-Host "Downloading $url"
    Invoke-WebRequest -Uri $url -OutFile $out
  }
}

$LuaTag = "v5.4.6"; $SockTag = "v3.1.0"
Fetch "https://codeload.github.com/lua/lua/tar.gz/refs/tags/$LuaTag" (Join-Path $TC "lua.tar.gz")
Fetch "https://codeload.github.com/lunarmodules/luasocket/tar.gz/refs/tags/$SockTag" (Join-Path $TC "luasocket.tar.gz")
Push-Location $TC
if (-not (Test-Path "lua-5.4.6")) { tar xzf lua.tar.gz }
if (-not (Test-Path "luasocket-3.1.0")) { tar xzf luasocket.tar.gz }
Pop-Location

$LuaSrc = Join-Path $TC "lua-5.4.6"
$SockSrc = Join-Path $TC "luasocket-3.1.0/src"

$cl = Get-Command cl.exe -ErrorAction SilentlyContinue
$gcc = Get-Command gcc.exe -ErrorAction SilentlyContinue

if ($cl) {
  Write-Host "Building with MSVC (cl.exe)"
  Push-Location $LuaSrc
  # Lua core sources (exclude lua.c / luac.c which have main()).
  $core = Get-ChildItem *.c | Where-Object { $_.Name -notin @("lua.c","luac.c","ltests.c") } | ForEach-Object { $_.Name }
  cl /nologo /O2 /MD /DLUA_BUILD_AS_DLL /DLUA_LIB /DLUA_CORE /Fe:lua54.dll /LD $core
  cl /nologo /O2 /MD /DLUA_BUILD_AS_DLL /Fe:lua.exe lua.c lua54.lib
  Pop-Location
  Copy-Item (Join-Path $LuaSrc "lua.exe") $Runtime -Force
  Copy-Item (Join-Path $LuaSrc "lua54.dll") $Runtime -Force
  Copy-Item (Join-Path $LuaSrc "lua54.lib") $TC -Force

  Push-Location $SockSrc
  $sock = @("luasocket.c","timeout.c","buffer.c","io.c","auxiliar.c","options.c","inet.c","except.c","select.c","tcp.c","udp.c","wsocket.c","compat.c")
  cl /nologo /O2 /MD /I"$LuaSrc" /DLUASOCKET_API="__declspec(dllexport)" /DMIME_API="__declspec(dllexport)" /DLUA_BUILD_AS_DLL `
     /Fe:core.dll /LD $sock /link /LIBPATH:"$TC" lua54.lib ws2_32.lib
  Copy-Item core.dll (Join-Path $Runtime "socket/core.dll") -Force
  cl /nologo /O2 /MD /I"$LuaSrc" /DMIME_API="__declspec(dllexport)" /DLUA_BUILD_AS_DLL /Fe:mimecore.dll /LD mime.c compat.c /link /LIBPATH:"$TC" lua54.lib
  Copy-Item mimecore.dll (Join-Path $Runtime "mime/core.dll") -Force
  Pop-Location
}
elseif ($gcc) {
  Write-Host "Building with MinGW (gcc)"
  Push-Location $LuaSrc
  $core = Get-ChildItem *.c | Where-Object { $_.Name -notin @("lua.c","luac.c","ltests.c") } | ForEach-Object { $_.Name }
  gcc -O2 -shared -DLUA_BUILD_AS_DLL -DLUA_LIB -DLUA_CORE -o lua54.dll $core
  gcc -O2 -DLUA_BUILD_AS_DLL -o lua.exe lua.c -L. -llua54
  Pop-Location
  Copy-Item (Join-Path $LuaSrc "lua.exe") $Runtime -Force
  Copy-Item (Join-Path $LuaSrc "lua54.dll") $Runtime -Force
  Push-Location $SockSrc
  $sock = @("luasocket.c","timeout.c","buffer.c","io.c","auxiliar.c","options.c","inet.c","except.c","select.c","tcp.c","udp.c","wsocket.c","compat.c")
  gcc -O2 -shared -I"$LuaSrc" -DLUA_BUILD_AS_DLL -o core.dll $sock -L"$LuaSrc" -llua54 -lws2_32
  Copy-Item core.dll (Join-Path $Runtime "socket/core.dll") -Force
  gcc -O2 -shared -I"$LuaSrc" -DLUA_BUILD_AS_DLL -o mimecore.dll mime.c compat.c -L"$LuaSrc" -llua54
  Copy-Item mimecore.dll (Join-Path $Runtime "mime/core.dll") -Force
  Pop-Location
}
else {
  Write-Error "No compiler found. Install Visual Studio Build Tools (C++) or MSYS2 MinGW-w64, then re-run. Or download a prebuilt runtime from Releases."
  exit 1
}

# Sanity check.
$lua = Join-Path $Runtime "lua.exe"
$env:LUA_CPATH = "$Runtime/?.dll"
$env:LUA_PATH = "$Root/mod/SupralandOnline/Scripts/vendor/?.lua"
& $lua -e "local s=require('socket'); print('LuaSocket ' .. s._VERSION .. ' OK')"
Write-Host "Bridge runtime built at $Runtime"