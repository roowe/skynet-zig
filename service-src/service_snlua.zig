//! Lua service state and first-message bootstrap.
const std = @import("std");
const lua = @import("lua");

extern "c" fn luaopen_skynet_core(state: ?*lua.lua_State) c_int;
extern "c" fn luaopen_skynet_socketdriver(state: ?*lua.lua_State) c_int;
extern "c" fn luaopen_lpeg(state: ?*lua.lua_State) c_int;
extern "c" fn luaopen_sproto_core(state: ?*lua.lua_State) c_int;
extern "c" fn skynet_lua_newstate(seed: c_uint) ?*lua.lua_State;

var service_seed: c_uint = undefined;

pub fn initRuntime() void {
    lua.luaL_initcodecache();
    // Cached Lua prototypes share hashed strings across service VMs.
    service_seed = lua.luaL_makeseed(null);
}

pub fn Service(comptime host: type) type {
    return struct {
        const Launch = struct {
            context: *host.CContext,
            args: []const u8,
        };

        pub fn create() callconv(.c) ?*anyopaque {
            return skynet_lua_newstate(service_seed);
        }

        pub fn release(instance: *anyopaque) callconv(.c) void {
            lua.lua_close(@ptrCast(instance));
        }

        pub fn initialize(instance: *anyopaque, context: *host.CContext, parameter: ?[*:0]const u8) callconv(.c) c_int {
            const args = std.mem.span(parameter orelse return 1);
            if (args.len == 0) {
                std.debug.print("snlua requires a service name\n", .{});
                return 1;
            }
            host.skynet_callback(context, instance, launch);
            // Messages sent during init are published when the service becomes ready.
            const result = host.skynet_send(context, 0, host.contextHandle(context), 0, 0, @constCast(args.ptr), args.len);
            return @intFromBool(result < 0);
        }

        fn launch(context: *host.CContext, instance: ?*anyopaque, kind: c_int, session: c_int, _: u32, data: ?*const anyopaque, size: usize) callconv(.c) c_int {
            std.debug.assert(kind == 0 and session == 0);
            host.skynet_callback(context, null, null);
            const state: *lua.lua_State = @ptrCast(instance.?);
            const args: [*]const u8 = @ptrCast(data.?);
            var request: Launch = .{ .context = context, .args = args[0..size] };

            lua.lua_pushcclosure(state, traceback, 0);
            lua.lua_pushcclosure(state, runLoader, 0);
            lua.lua_pushlightuserdata(state, &request);
            if (lua.lua_pcallk(state, 1, 0, 1, 0, null) != lua.LUA_OK) {
                const message = lua.lua_tolstring(state, -1, null);
                std.debug.print("snlua loader error: {s}\n", .{std.mem.span(message)});
                host.failLaunch(context);
            }
            lua.lua_settop(state, 0);
            return 0;
        }

        fn runLoader(state: ?*lua.lua_State) callconv(.c) c_int {
            // All Lua allocations during setup run under launch's protected call.
            const request: *const Launch = @ptrCast(@alignCast(lua.lua_touserdata(state, 1).?));
            lua.lua_pushboolean(state, 1);
            lua.lua_setfield(state, lua.LUA_REGISTRYINDEX, "LUA_NOENV");
            lua.luaL_openlibs(state);
            lua.lua_pushlightuserdata(state, request.context);
            lua.lua_setfield(state, lua.LUA_REGISTRYINDEX, "skynet_context");

            lua.luaL_requiref(state, "skynet.codecache", lua.luaopen_cache, 0);
            _ = lua.lua_getglobal(state, "package");
            _ = lua.lua_getfield(state, -1, "preload");
            lua.lua_pushcclosure(state, luaopen_skynet_core, 0);
            lua.lua_setfield(state, -2, "skynet.core");
            lua.lua_pushcclosure(state, luaopen_skynet_socketdriver, 0);
            lua.lua_setfield(state, -2, "skynet.socketdriver");
            lua.lua_pushcclosure(state, luaopen_lpeg, 0);
            lua.lua_setfield(state, -2, "lpeg");
            lua.lua_pushcclosure(state, luaopen_sproto_core, 0);
            lua.lua_setfield(state, -2, "sproto.core");
            lua.lua_settop(state, 0);

            for ([_]struct { env: [*:0]const u8, global: [*:0]const u8, default: ?[*:0]const u8 }{
                .{ .env = "lua_path", .global = "LUA_PATH", .default = "./lualib/?.lua;./lualib/?/init.lua" },
                .{ .env = "lua_cpath", .global = "LUA_CPATH", .default = "./luaclib/?.so" },
                .{ .env = "luaservice", .global = "LUA_SERVICE", .default = "./service/?.lua" },
                .{ .env = "preload", .global = "LUA_PRELOAD", .default = null },
            }) |setting| {
                _ = lua.lua_pushstring(state, host.skynet_command(request.context, "GETENV", setting.env) orelse setting.default);
                lua.lua_setglobal(state, setting.global);
            }

            const loader = host.skynet_command(request.context, "GETENV", "lualoader") orelse "./lualib/loader.lua";
            if (lua.luaL_loadfilex(state, loader, null) != lua.LUA_OK) return lua.lua_error(state);
            _ = lua.lua_pushlstring(state, request.args.ptr, request.args.len);
            lua.lua_callk(state, 1, 0, 0, null);
            return 0;
        }

        fn traceback(state: ?*lua.lua_State) callconv(.c) c_int {
            const message = lua.lua_tolstring(state, 1, null);
            lua.luaL_traceback(state, state, if (message == null) "(error object is not a string)" else message, 1);
            return 1;
        }
    };
}
