//! Dynamic C service entry points from the upstream module ABI.
const std = @import("std");
const server = @import("skynet_server.zig");
const Allocator = std.mem.Allocator;
const Create = *const fn () callconv(.c) ?*anyopaque;

/// Keep libraries loaded until all service release callbacks have returned.
pub const Registry = struct {
    allocator: Allocator,
    io: std.Io,
    cpath: []const u8,
    snlua: Module,
    mutex: std.Io.Mutex = .init,
    loaded: std.StringHashMapUnmanaged(Module) = .empty,

    pub fn get(self: *Registry, name: []const u8, explicit_path: ?[*:0]const u8) !Module {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.loaded.get(name)) |module| return module;
        if (explicit_path == null and std.mem.eql(u8, name, "snlua")) return self.snlua;
        const module = if (explicit_path) |path|
            try Module.open(self.allocator, name, path)
        else
            try Module.search(self.allocator, name, self.cpath);
        errdefer module.close();
        const key = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(key);
        try self.loaded.putNoClobber(self.allocator, key, module);
        return module;
    }

    pub fn deinit(self: *Registry) void {
        var it = self.loaded.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.close();
            self.allocator.free(entry.key_ptr.*);
        }
        self.loaded.deinit(self.allocator);
    }
};

pub const Module = struct {
    library: ?*anyopaque = null,
    create: ?Create,
    initialize: server.CInit,
    release: ?server.CRelease,

    pub fn open(allocator: Allocator, name: []const u8, path: [*:0]const u8) !Module {
        const base = try symbolBase(name);
        const library = std.c.dlopen(path, .{ .NOW = true, .GLOBAL = true }) orelse {
            const detail = std.c.dlerror().?;
            std.debug.print("Could not load {s} ({s})\n", .{ path, detail });
            return error.LibraryOpenFailed;
        };
        return fromLibrary(allocator, base, library);
    }

    pub fn search(allocator: Allocator, name: []const u8, cpath: []const u8) !Module {
        const base = try symbolBase(name);
        var templates = std.mem.tokenizeScalar(u8, cpath, ';');
        while (templates.next()) |template| {
            const marker = std.mem.indexOfScalar(u8, template, '?') orelse return error.InvalidModulePath;
            const path = try allocator.printSentinel("{s}{s}{s}", .{ template[0..marker], name, template[marker + 1 ..] }, 0);
            defer allocator.free(path);
            const library = std.c.dlopen(path, .{ .NOW = true, .GLOBAL = true }) orelse continue;
            return fromLibrary(allocator, base, library);
        }
        if (std.c.dlerror()) |detail| {
            std.debug.print("Could not load {s} through cpath ({s})\n", .{ name, detail });
        }
        return error.LibraryOpenFailed;
    }

    fn symbolBase(name: []const u8) error{InvalidModuleName}![]const u8 {
        const base = if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| name[dot + 1 ..] else name;
        if (base.len == 0) return error.InvalidModuleName;
        return base;
    }

    fn fromLibrary(allocator: Allocator, base: []const u8, library: *anyopaque) !Module {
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
        if (self.library) |library| _ = std.c.dlclose(library);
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
