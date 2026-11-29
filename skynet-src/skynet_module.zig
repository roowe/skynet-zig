//! Dynamic C service entry points from the upstream module ABI.
const std = @import("std");
const server = @import("skynet_server.zig");
const Allocator = std.mem.Allocator;
const Create = *const fn () callconv(.c) ?*anyopaque;

pub const Module = struct {
    library: *anyopaque,
    create: ?Create,
    initialize: server.CInit,
    release: ?server.CRelease,

    pub fn open(allocator: Allocator, name: []const u8, path: [*:0]const u8) !Module {
        const base = if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| name[dot + 1 ..] else name;
        if (base.len == 0) return error.InvalidModuleName;

        const library = std.c.dlopen(path, .{ .NOW = true, .GLOBAL = true }) orelse {
            const detail = std.c.dlerror().?;
            std.debug.print("Could not load {s} ({s})\n", .{ path, detail });
            return error.LibraryOpenFailed;
        };
        errdefer _ = std.c.dlclose(library);

        return .{
            .library = library,
            .initialize = try lookup(server.CInit, allocator, library, base, "_init") orelse return error.MissingInit,
            .create = try lookup(Create, allocator, library, base, "_create"),
            .release = try lookup(server.CRelease, allocator, library, base, "_release"),
        };
    }

    pub fn createInstance(self: Module) error{ModuleCreateFailed}!*anyopaque {
        if (self.create) |create| return create() orelse error.ModuleCreateFailed;
        return @ptrFromInt(std.math.maxInt(usize));
    }

    pub fn close(self: Module) void {
        _ = std.c.dlclose(self.library);
    }

    fn lookup(
        comptime Function: type,
        allocator: Allocator,
        library: *anyopaque,
        base: []const u8,
        suffix: []const u8,
    ) Allocator.Error!?Function {
        const symbol = try allocator.printSentinel("{s}{s}", .{ base, suffix }, 0);
        defer allocator.free(symbol);
        const entry = std.c.dlsym(library, symbol) orelse return null;
        return @ptrCast(@alignCast(entry));
    }
};
