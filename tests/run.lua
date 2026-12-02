-- Unit test runner. Usage: lua tests/run.lua [name-filter]
-- Sets package.path so both the mod scripts and tests resolve.
local root = (arg and arg[0] and arg[0]:match("^(.*)tests/run%.lua$")) or ""
package.path = root .. "mod/SupralandOnline/Scripts/?.lua;" ..
               root .. "bridge/?.lua;" ..
               root .. "tests/?.lua;" .. package.path

local H = require("harness")
if arg and arg[1] then H.only(arg[1]) end

require("test_protocol")
require("test_world")
require("test_progression")
require("test_avatar")
require("test_integration")
require("test_fullsync")
require("test_interface")
require("test_sync_quality")
require("test_nametag")
require("test_name_entry")
require("test_story_secrets")
require("test_threading")
require("test_actor_enum")
require("test_perf")
require("test_auto_join")
require("test_spawn_file")
require("test_join_watchdog")

print("== unit + loopback integration tests ==")
local ok = H.run()
os.exit(ok and 0 or 1)