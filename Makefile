# Supraland Online — dev tasks
# The game mod itself is plain Lua under mod/SupralandOnline/Scripts.
# These targets build a local Lua+LuaSocket toolchain to run the headless tests.

LUA := .toolchain/lua-5.4.6/lua
MOD := mod/SupralandOnline

.PHONY: help toolchain test test-tcp test-all sim package dashboard clean

help:
	@echo "Targets:"
	@echo "  make toolchain   Build local Lua 5.4 + LuaSocket (dev/CI only)"
	@echo "  make test        Run unit + loopback integration tests"
	@echo "  make test-tcp    Run real-TCP integration tests"
	@echo "  make test-all    Run everything"
	@echo "  make sim         Run the headless co-op simulator/demo"
	@echo "  make dashboard   Launch the live co-op sync dashboard (port 3000)"
	@echo "  make package     Build release/SupralandOnline-<ver>.zip"
	@echo "  make clean       Remove build toolchain + release artifacts"

toolchain:
	@bash tools/build_toolchain.sh

$(LUA):
	@bash tools/build_toolchain.sh

test: $(LUA)
	@$(LUA) tests/run.lua

test-tcp: $(LUA)
	@$(LUA) tests/run_tcp.lua

test-all: test test-tcp

sim: $(LUA)
	@$(LUA) tools/sim.lua

dashboard: $(LUA)
	@node tools/dashboard_server.js

package:
	@bash tools/package.sh

clean:
	rm -rf .toolchain release