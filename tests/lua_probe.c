#include <lauxlib.h>

static int
increment(lua_State *state) {
    lua_pushnumber(state, luaL_checknumber(state, 1) + 1);
    return 1;
}

LUAMOD_API int
luaopen_lua_probe(lua_State *state) {
    luaL_checkversion(state);
    lua_pushcfunction(state, increment);
    return 1;
}
