//! Host error output used by the original Lua C extension.
const std = @import("std");

export fn skynet_log_error(message: [*]const u8, len: usize) void {
    std.debug.print("{s}\n", .{message[0..len]});
}
