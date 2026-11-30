//! Common readiness contract for the socket server.
const builtin = @import("builtin");

pub const Interest = struct {
    read: bool = true,
    write: bool = false,
};

pub const Ready = struct {
    id: i32,
    readable: bool = false,
    writable: bool = false,
    eof: bool = false,
    failed: bool = false,
};

pub const Poller = switch (builtin.os.tag) {
    .linux => @import("socket_epoll.zig").Poller,
    .macos => @import("socket_kqueue.zig").Poller,
    else => @compileError("socket polling requires Linux or macOS"),
};
