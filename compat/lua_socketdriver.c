/* Reuse the pinned binding's buffer and TCP functions. Only the functions in
 * these registration tables have host backends in this build. */
#include <lua.h>
#include <lauxlib.h>
#include <limits.h>
#undef LUAMOD_API
#define LUAMOD_API static
#define luaopen_skynet_socketdriver upstream_socketdriver
#include "../lualib-src/lua-socket.c"
#undef luaopen_skynet_socketdriver

static int
udp_unavailable(lua_State *L) {
    return luaL_error(L, "UDP sockets are not supported");
}

static const char *
tcp_endpoint(lua_State *L, int *port) {
    size_t size;
    const char *address = luaL_checklstring(L, 1, &size);
    if (!lua_isnoneornil(L, 2)) {
        lua_Integer value = luaL_checkinteger(L, 2);
        luaL_argcheck(L, value >= 0 && value <= UINT16_MAX, 2, "invalid port");
        *port = (int)value;
        return address;
    }
    /* Keep missing arguments nil while the parser uses this scratch space. */
    lua_settop(L, 3);
    char *scratch = lua_newuserdatauv(L, size + 1, 0);
    return address_port(L, scratch, address, 2, port);
}

static int
listen_tcp(lua_State *L) {
    int port;
    lua_Integer backlog = luaL_optinteger(L, 3, BACKLOG);
    luaL_argcheck(L, backlog >= 0 && backlog <= INT_MAX, 3, "invalid backlog");
    const char *host = tcp_endpoint(L, &port);
    struct skynet_context *ctx = lua_touserdata(L, lua_upvalueindex(1));
    int id = skynet_socket_listen(ctx, host, port, (int)backlog);
    if (id < 0) return luaL_error(L, "Listen error");
    lua_pushinteger(L, id);
    return 1;
}

static int
connect_tcp(lua_State *L) {
    int port;
    const char *host = tcp_endpoint(L, &port);
    luaL_argcheck(L, port > 0, 1, "invalid port");
    struct skynet_context *ctx = lua_touserdata(L, lua_upvalueindex(1));
    int id = skynet_socket_connect(ctx, host, port);
    if (id < 0) return luaL_error(L, "Connect error");
    lua_pushinteger(L, id);
    return 1;
}

static int
bind_fd(lua_State *L) {
    lbind(L);
    if (lua_tointeger(L, -1) < 0) return luaL_error(L, "Bind error");
    return 1;
}

int
luaopen_skynet_socketdriver(lua_State *L) {
    static const luaL_Reg buffer[] = {
        {"buffer", lnewbuffer}, {"push", lpushbuffer}, {"pop", lpopbuffer},
        {"drop", ldrop}, {"readall", lreadall}, {"clear", lclearbuffer},
        {"readline", lreadline}, {"str2p", lstr2p}, {"header", lheader},
        {"info", linfo}, {"unpack", lunpack}, {"resolve", lresolve},
        {"udp", udp_unavailable}, {"udp_connect", udp_unavailable},
        {"udp_dial", udp_unavailable}, {"udp_listen", udp_unavailable},
        {"udp_send", udp_unavailable}, {"udp_address", udp_unavailable},
        {NULL, NULL},
    };
    static const luaL_Reg tcp[] = {
        {"connect", connect_tcp}, {"close", lclose}, {"shutdown", lshutdown},
        {"listen", listen_tcp}, {"send", lsend}, {"lsend", lsendlow},
        {"bind", bind_fd}, {"start", lstart}, {"pause", lpause},
        {"nodelay", lnodelay}, {NULL, NULL},
    };
    luaL_checkversion(L);
    luaL_newlib(L, buffer);
    lua_getfield(L, LUA_REGISTRYINDEX, "skynet_context");
    if (lua_touserdata(L, -1) == NULL)
        return luaL_error(L, "Init skynet context first");
    luaL_setfuncs(L, tcp, 1);
    return 1;
}
