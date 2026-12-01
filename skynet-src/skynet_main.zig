//! Command line and Lua startup configuration for a single node.
const std = @import("std");
const lua = @import("lua");
const Environment = @import("skynet_env.zig").Environment;
const start = @import("skynet_start.zig");

comptime {
    _ = @import("skynet_error.zig");
}

const config_loader =
    \\local values = {}
    \\local directory = "./"
    \\local function include(name)
    \\    local full = name:sub(1, 1) == "/" and name or directory .. name
    \\    local file = assert(io.open(full, "r"))
    \\    local code, read_error = file:read("a")
    \\    file:close()
    \\    code = assert(code, read_error):gsub("%$([%w_]+)", function(key)
    \\        return assert(os.getenv(key), "os.getenv() failed: " .. key)
    \\    end)
    \\    local previous = directory
    \\    directory = full:match("^(.*/)") or "./"
    \\    assert(load(code, "@" .. full, "t", values))()
    \\    directory = previous
    \\end
    \\setmetatable(values, { __index = { include = include } })
    \\include(...)
    \\setmetatable(values, nil)
    \\return values
;

pub fn main(init: std.process.Init) u8 {
    @import("snlua").initRuntime();
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch |err| {
        std.debug.print("Could not read command-line arguments ({t})\n", .{err});
        return 1;
    };
    if (args.len < 2 or args.len > 4) {
        std.debug.print("Usage: skynet <config-file>\n       skynet <module> <library-path> [parameter]\n", .{});
        return 2;
    }

    const result = if (args.len == 2)
        runConfig(init, args[1])
    else
        start.run(init.gpa, init.io, args[1], args[2], if (args.len == 4) args[3].ptr else null);
    result catch |err| {
        std.debug.print("Could not start {s} ({t})\n", .{ args[1], err });
        return 1;
    };
    return 0;
}

fn runConfig(init: std.process.Init, path: []const u8) !void {
    const allocator = init.gpa;
    var env = try loadConfig(allocator, path);
    defer env.deinit(allocator);
    for ([_][2][]const u8{
        .{ "thread", "8" },
        .{ "harbor", "1" },
        .{ "cpath", "./cservice/?.so" },
        .{ "bootstrap", "snlua bootstrap" },
        .{ "logservice", "logger" },
        .{ "profile", "true" },
    }) |entry| _ = try env.set(allocator, entry[0], entry[1]);

    const threads = configInteger(env.get("thread").?) orelse return error.InvalidThreadCount;
    if (threads < 1 or threads > 1024) return error.InvalidThreadCount;
    const harbor = std.math.cast(u8, configInteger(env.get("harbor").?) orelse return error.InvalidHarbor) orelse
        return error.InvalidHarbor;

    const bootstrap = std.mem.trimStart(u8, env.get("bootstrap").?, &std.ascii.whitespace);
    if (bootstrap.len == 0) return error.InvalidBootstrap;
    const name_end = std.mem.indexOfAny(u8, bootstrap, &std.ascii.whitespace) orelse bootstrap.len;
    const parameter = try allocator.dupeSentinel(u8, std.mem.trimStart(u8, bootstrap[name_end..], &std.ascii.whitespace), 0);
    defer allocator.free(parameter);

    try start.runConfigured(allocator, init.io, bootstrap[0..name_end], env.get("cpath").?, parameter, .{
        .thread = @intCast(threads),
        .harbor = harbor,
        .environment = &env,
    });
}

// Match Skynet's decimal prefix conversion, including Lua values such as "2.0".
fn configInteger(value: [:0]const u8) ?c_long {
    const start_ptr: [*:0]const c_char = @ptrCast(value.ptr);
    var end: [*:0]c_char = undefined;
    const number = std.c.strtol(start_ptr, &end, 10);
    return if (end == start_ptr) null else number;
}

fn loadConfig(allocator: std.mem.Allocator, path: []const u8) !Environment {
    const state = lua.luaL_newstate() orelse return error.OutOfMemory;
    defer lua.lua_close(state);
    lua.luaL_openlibs(state);

    if (lua.luaL_loadbufferx(state, config_loader.ptr, config_loader.len, "=skynet config loader", "t") != lua.LUA_OK) {
        return reportConfigError(state);
    }
    _ = lua.lua_pushlstring(state, path.ptr, path.len);
    if (lua.lua_pcallk(state, 1, 1, 0, 0, null) != lua.LUA_OK) return reportConfigError(state);

    var env: Environment = .{};
    errdefer env.deinit(allocator);
    lua.lua_pushnil(state);
    while (lua.lua_next(state, -2) != 0) {
        if (lua.lua_type(state, -2) != lua.LUA_TSTRING) return error.InvalidConfigKey;
        const key = readLuaString(state, -2) orelse unreachable;
        const value = switch (lua.lua_type(state, -1)) {
            lua.LUA_TBOOLEAN => if (lua.lua_toboolean(state, -1) != 0) "true" else "false",
            lua.LUA_TSTRING, lua.LUA_TNUMBER => readLuaString(state, -1) orelse return error.InvalidConfigValue,
            else => {
                std.debug.print("Invalid config value for {s}\n", .{key});
                return error.InvalidConfigValue;
            },
        };
        if (std.mem.indexOfScalar(u8, key, 0) != null or std.mem.indexOfScalar(u8, value, 0) != null) {
            return error.InvalidConfigValue;
        }
        _ = try env.set(allocator, key, value);
        lua.lua_settop(state, -2);
    }
    return env;
}

fn readLuaString(state: *lua.lua_State, index: c_int) ?[]const u8 {
    var len: usize = 0;
    const ptr = lua.lua_tolstring(state, index, &len);
    return if (ptr == null) null else ptr[0..len];
}

fn reportConfigError(state: *lua.lua_State) error{ConfigLoadFailed} {
    if (readLuaString(state, -1)) |message| std.debug.print("{s}\n", .{message});
    return error.ConfigLoadFailed;
}
