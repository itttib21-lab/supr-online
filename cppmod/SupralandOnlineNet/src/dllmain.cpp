// ============================================================================
// SupralandOnlineNet — optional single-process C++ transport for UE4SS
// ============================================================================
// STATUS: ADVANCED SKELETON. Provided as a starting point for users who want a
// single-process mod (no companion bridge). It is NOT compiled/tested in the
// project's CI Linux job; build it against YOUR UE4SS version and test in-game.
// The default, tested path is the companion bridge (see ../../bridge + docs).
//
// What it does: registers a `sonet` Lua table backed by non-blocking WinSock TCP.
// A Lua backend (SonetTransport, sketch in ../README.md) consumes it with the
// same interface as net/transport.lua, so the tested sync engine runs in-process.
//
// Build: drop this folder into UE4SS's cppmods/ and build with the UE4SS xmake
// tree (see ../README.md). Requires the UE4SS source + MSVC + xmake.
// ============================================================================
#include <Mod/CppUserModBase.hpp>
#include <lua.hpp>

#include <winsock2.h>
#include <ws2tcpip.h>
#pragma comment(lib, "ws2_32.lib")

#include <chrono>
#include <cstdint>
#include <map>
#include <string>
#include <vector>

namespace {

struct Conn {
    SOCKET sock = INVALID_SOCKET;
    bool connecting = false;
    bool open = false;
    std::string outbox;
};

struct Net {
    bool wsa_started = false;
    SOCKET listener = INVALID_SOCKET;
    std::map<int, Conn> conns;
    int next_id = 1;

    void ensure_wsa() {
        if (!wsa_started) { WSADATA d; WSAStartup(MAKEWORD(2, 2), &d); wsa_started = true; }
    }
    static void set_nonblocking(SOCKET s) { u_long mode = 1; ioctlsocket(s, FIONBIO, &mode); }
};

Net g_net;

double now_seconds() {
    using namespace std::chrono;
    return duration<double>(steady_clock::now().time_since_epoch()).count();
}

// sonet.gettime() -> number
int l_gettime(lua_State* L) { lua_pushnumber(L, now_seconds()); return 1; }

// sonet.listen(host, port) -> listener_ok(bool), err?
int l_listen(lua_State* L) {
    g_net.ensure_wsa();
    const char* host = luaL_optstring(L, 1, "0.0.0.0");
    int port = (int)luaL_checkinteger(L, 2);
    SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (s == INVALID_SOCKET) { lua_pushboolean(L, 0); lua_pushstring(L, "socket failed"); return 2; }
    BOOL reuse = TRUE; setsockopt(s, SOL_SOCKET, SO_REUSEADDR, (const char*)&reuse, sizeof(reuse));
    sockaddr_in addr{}; addr.sin_family = AF_INET; addr.sin_port = htons((u_short)port);
    inet_pton(AF_INET, host, &addr.sin_addr);
    if (bind(s, (sockaddr*)&addr, sizeof(addr)) == SOCKET_ERROR) {
        closesocket(s); lua_pushboolean(L, 0); lua_pushstring(L, "bind failed"); return 2;
    }
    if (listen(s, 8) == SOCKET_ERROR) {
        closesocket(s); lua_pushboolean(L, 0); lua_pushstring(L, "listen failed"); return 2;
    }
    Net::set_nonblocking(s);
    g_net.listener = s;
    lua_pushboolean(L, 1); return 1;
}

// sonet.connect(host, port) -> conn_id, err?
int l_connect(lua_State* L) {
    g_net.ensure_wsa();
    const char* host = luaL_checkstring(L, 1);
    int port = (int)luaL_checkinteger(L, 2);
    SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (s == INVALID_SOCKET) { lua_pushnil(L); lua_pushstring(L, "socket failed"); return 2; }
    Net::set_nonblocking(s);
    sockaddr_in addr{}; addr.sin_family = AF_INET; addr.sin_port = htons((u_short)port);
    inet_pton(AF_INET, host, &addr.sin_addr);
    connect(s, (sockaddr*)&addr, sizeof(addr)); // non-blocking: completes in background
    int id = g_net.next_id++;
    Conn c; c.sock = s; c.connecting = true; g_net.conns[id] = c;
    lua_pushinteger(L, id); return 1;
}

// sonet.send(conn_id, data) -> ok(bool)
int l_send(lua_State* L) {
    int id = (int)luaL_checkinteger(L, 1);
    size_t len = 0; const char* data = luaL_checklstring(L, 2, &len);
    auto it = g_net.conns.find(id);
    if (it == g_net.conns.end() || !it->second.open) { lua_pushboolean(L, 0); return 1; }
    it->second.outbox.append(data, len);
    lua_pushboolean(L, 1); return 1;
}

// sonet.close(conn_id)
int l_close(lua_State* L) {
    int id = (int)luaL_checkinteger(L, 1);
    auto it = g_net.conns.find(id);
    if (it != g_net.conns.end()) { closesocket(it->second.sock); g_net.conns.erase(it); }
    return 0;
}

static void push_event(lua_State* L, int idx, const char* type, int conn, const char* data, size_t len) {
    lua_newtable(L);
    lua_pushstring(L, type); lua_setfield(L, -2, "event");
    lua_pushinteger(L, conn); lua_setfield(L, -2, "conn");
    if (data) { lua_pushlstring(L, data, len); lua_setfield(L, -2, "data"); }
    lua_rawseti(L, -2, idx);
}

// sonet.poll() -> { {event,conn,data?}, ... }
int l_poll(lua_State* L) {
    lua_newtable(L);
    int idx = 1;

    // Accept new connections.
    if (g_net.listener != INVALID_SOCKET) {
        while (true) {
            SOCKET c = accept(g_net.listener, nullptr, nullptr);
            if (c == INVALID_SOCKET) break;
            Net::set_nonblocking(c);
            int id = g_net.next_id++;
            Conn nc; nc.sock = c; nc.open = true; g_net.conns[id] = nc;
            push_event(L, idx++, "connected", id, nullptr, 0);
        }
    }

    std::vector<int> dead;
    for (auto& [id, c] : g_net.conns) {
        // Resolve pending connect.
        if (c.connecting) {
            fd_set w; FD_ZERO(&w); FD_SET(c.sock, &w);
            timeval tv{0, 0};
            if (select(0, nullptr, &w, nullptr, &tv) > 0) { c.connecting = false; c.open = true; push_event(L, idx++, "connected", id, nullptr, 0); }
            continue;
        }
        if (!c.open) continue;
        // Read available bytes.
        char buf[8192];
        while (true) {
            int n = recv(c.sock, buf, sizeof(buf), 0);
            if (n > 0) { push_event(L, idx++, "message", id, buf, (size_t)n); }
            else if (n == 0) { dead.push_back(id); break; }
            else { int e = WSAGetLastError(); if (e != WSAEWOULDBLOCK) dead.push_back(id); break; }
        }
        // Flush outbox.
        if (!c.outbox.empty()) {
            int sent = send(c.sock, c.outbox.data(), (int)c.outbox.size(), 0);
            if (sent > 0) c.outbox.erase(0, (size_t)sent);
            else if (sent == SOCKET_ERROR && WSAGetLastError() != WSAEWOULDBLOCK) dead.push_back(id);
        }
    }
    for (int id : dead) {
        auto it = g_net.conns.find(id);
        if (it != g_net.conns.end()) { closesocket(it->second.sock); g_net.conns.erase(it); }
        push_event(L, idx++, "disconnected", id, nullptr, 0);
    }
    return 1;
}

const luaL_Reg SONET_FUNCS[] = {
    {"gettime", l_gettime}, {"listen", l_listen}, {"connect", l_connect},
    {"send", l_send}, {"close", l_close}, {"poll", l_poll}, {nullptr, nullptr},
};

void register_sonet(lua_State* L) {
    lua_newtable(L);
    luaL_setfuncs(L, SONET_FUNCS, 0);
    lua_setglobal(L, "sonet");
}

} // namespace

class SupralandOnlineNet : public RC::CppUserModBase {
public:
    SupralandOnlineNet() : CppUserModBase() {
        ModName = STR("SupralandOnlineNet");
        ModVersion = STR("0.1.0");
        ModDescription = STR("Single-process TCP transport (sonet) for Supraland Online");
        ModAuthors = STR("Supraland Online contributors");
    }
    ~SupralandOnlineNet() override = default;

    auto on_lua_start(RC::LuaMadeSimple::Lua& lua, RC::LuaMadeSimple::Lua& main_lua,
                      RC::LuaMadeSimple::Lua& async_lua, RC::LuaMadeSimple::Lua* hook_lua) -> void override {
        // Register into every Lua instance the mod uses.
        register_sonet(lua.get_lua_state());
        register_sonet(main_lua.get_lua_state());
        register_sonet(async_lua.get_lua_state());
        if (hook_lua) register_sonet(hook_lua->get_lua_state());
    }
};

#define SUPRALANDONLINENET_API __declspec(dllexport)
extern "C" {
    SUPRALANDONLINENET_API RC::CppUserModBase* start_mod() { return new SupralandOnlineNet(); }
    SUPRALANDONLINENET_API void uninstall_mod(RC::CppUserModBase* mod) {
        for (auto& [id, c] : g_net.conns) closesocket(c.sock);
        if (g_net.listener != INVALID_SOCKET) closesocket(g_net.listener);
        if (g_net.wsa_started) WSACleanup();
        delete mod;
    }
}