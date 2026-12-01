-- Build config for the optional C++ transport mod.
-- Drop this folder into UE4SS's cppmods/ directory and build with the UE4SS
-- xmake tree. See ../README.md.
local projectName = "SupralandOnlineNet"

target(projectName)
    add_rules("ue4ss.mod")
    add_files("src/dllmain.cpp")
    add_links("ws2_32")