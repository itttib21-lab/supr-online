-- Real-TCP integration runner. Needs the platform LuaSocket core on cpath.
local root = (arg and arg[0] and arg[0]:match("^(.*)tests/run_tcp%.lua$")) or ""
package.path = root .. "mod/SupralandOnline/Scripts/?.lua;" ..
               root .. "mod/SupralandOnline/Scripts/vendor/?.lua;" ..
               root .. "bridge/?.lua;" ..
               root .. "tests/?.lua;" .. package.path
package.cpath = root .. ".toolchain/runtime/?.so;" .. package.cpath
local H = require("harness")
if arg and arg[1] then H.only(arg[1]) end
require("test_tcp")
require("test_bridge")
print("== integration (real TCP + companion bridge) ==")
os.exit(H.run() and 0 or 1)
