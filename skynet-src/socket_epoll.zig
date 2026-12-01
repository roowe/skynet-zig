//! Linux level-triggered readiness notifications.
const std = @import("std");
const c = std.c;
const EPOLL = std.os.linux.EPOLL;
const poll = @import("socket_poll.zig");

pub const Poller = struct {
    fd: c.fd_t,

    pub fn init() error{PollFailed}!Poller {
        const fd = c.epoll_create1(EPOLL.CLOEXEC);
        if (fd < 0) return error.PollFailed;
        return .{ .fd = fd };
    }

    pub fn deinit(self: Poller) void {
        _ = c.close(self.fd);
    }

    pub fn add(self: Poller, fd: c.fd_t, id: i32, interest: poll.Interest) error{PollFailed}!void {
        try self.control(EPOLL.CTL_ADD, fd, id, interest);
    }

    pub fn set(self: Poller, fd: c.fd_t, id: i32, interest: poll.Interest) error{PollFailed}!void {
        try self.control(EPOLL.CTL_MOD, fd, id, interest);
    }

    pub fn remove(self: Poller, fd: c.fd_t) void {
        _ = c.epoll_ctl(self.fd, EPOLL.CTL_DEL, fd, null);
    }

    fn control(self: Poller, operation: c_uint, fd: c.fd_t, id: i32, interest: poll.Interest) error{PollFailed}!void {
        var event: c.epoll_event = .{
            .events = (if (interest.read) @as(u32, EPOLL.IN | EPOLL.RDHUP) else 0) |
                (if (interest.write) @as(u32, EPOLL.OUT) else 0) |
                (if (!interest.read and !interest.write) @as(u32, EPOLL.ONESHOT) else 0),
            .data = .{ .u64 = @intCast(id) },
        };
        if (c.epoll_ctl(self.fd, operation, fd, &event) < 0) return error.PollFailed;
    }

    /// A negative timeout waits indefinitely.
    pub fn wait(self: Poller, milliseconds: c_int) error{PollFailed}!?poll.Ready {
        var events: [1]c.epoll_event = undefined;
        while (true) {
            const count = c.epoll_wait(self.fd, &events, events.len, milliseconds);
            if (count == 0) return null;
            if (count < 0) {
                if (c.errno(count) == .INTR) continue;
                return error.PollFailed;
            }
            const event = events[0];
            return .{
                .id = @intCast(event.data.u64),
                .readable = event.events & EPOLL.IN != 0,
                .writable = event.events & EPOLL.OUT != 0,
                .eof = event.events & (EPOLL.HUP | EPOLL.RDHUP) != 0,
                .failed = event.events & EPOLL.ERR != 0,
            };
        }
    }
};
