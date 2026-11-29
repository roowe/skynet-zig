//! Bootstrap a single C service and drive its messages until the node is idle.
const std = @import("std");
const Module = @import("skynet_module.zig").Module;
const Server = @import("skynet_server.zig").Server;

pub fn run(allocator: std.mem.Allocator, name: []const u8, path: [*:0]const u8, args: ?[*:0]const u8) !void {
    const module = try Module.open(allocator, name, path);
    defer module.close();
    var server = Server.init(allocator, 0);
    defer server.deinit();

    const instance = try module.createInstance();
    _ = try server.spawnC(instance, module.initialize, module.release, args);
    while (server.dispatchOne()) {}
}
