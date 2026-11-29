//! Command-line entry point for the single-node C service bootstrap.
const std = @import("std");
const start = @import("skynet_start.zig");

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch |err| {
        std.debug.print("Could not read command-line arguments ({t})\n", .{err});
        return 1;
    };
    if (args.len < 3 or args.len > 4) {
        std.debug.print("Usage: skynet <module> <library-path> [parameter]\n", .{});
        return 2;
    }

    start.run(init.gpa, init.io, args[1], args[2], if (args.len == 4) args[3].ptr else null) catch |err| {
        std.debug.print("Could not start {s} ({t})\n", .{ args[1], err });
        return 1;
    };
    return 0;
}
