/* Compile the pinned Lua library once, with a seeded form of luaL_newstate.
 * The standard panic and warning handlers are private to this translation unit. */
#include "onelua.c"

lua_State *
skynet_lua_newstate(unsigned seed) {
    lua_State *L = lua_newstate(luaL_alloc, NULL, seed);
    if (L != NULL) {
        lua_atpanic(L, panic);
        lua_setwarnf(L, warnfon, L);
    }
    return L;
}
