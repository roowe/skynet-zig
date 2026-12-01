//! macOS level-triggered readiness notifications.
const std = @import("std");
const c = std.c;
const poll = @import("socket_poll.zig");

pub const Poller = struct {
    fd: c.fd_t,

    pub fn init() error{PollFailed}!Poller {
        const fd = c.kqueue();
        if (fd < 0) return error.PollFailed;
        errdefer _ = c.close(fd);
        if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return error.PollFailed;
        return .{ .fd = fd };
    }

    pub fn deinit(self: Poller) void {
        _ = c.close(self.fd);
    }

    pub fn add(self: Poller, fd: c.fd_t, id: i32, interest: poll.Interest) error{PollFailed}!void {
        var changes: [2]c.Kevent = undefined;
        if (interest.read and interest.write) {
            changes = .{ change(fd, id, c.EVFILT.READ, true), change(fd, id, c.EVFILT.WRITE, true) };
            return self.submit(&changes);
        }
        const filter: i16 = if (interest.read) c.EVFILT.READ else c.EVFILT.WRITE;
        changes[0] = change(fd, id, filter, true);
        try self.submit(changes[0..1]);
    }

    pub fn set(self: Poller, fd: c.fd_t, id: i32, interest: poll.Interest) error{PollFailed}!void {
        try self.submit(&.{
            change(fd, id, c.EVFILT.READ, interest.read),
            change(fd, id, c.EVFILT.WRITE, interest.write),
        });
    }

    pub fn remove(self: Poller, fd: c.fd_t) void {
        for ([_]i16{ c.EVFILT.READ, c.EVFILT.WRITE }) |filter| {
            var event = change(fd, 0, filter, false);
            event.flags = c.EV.DELETE;
            self.submit(&.{event}) catch {};
        }
    }

    fn change(fd: c.fd_t, id: i32, filter: i16, enabled: bool) c.Kevent {
        return .{
            .ident = @intCast(fd),
            .filter = filter,
            .flags = c.EV.ADD | (if (enabled) @as(u16, c.EV.ENABLE) else c.EV.DISABLE),
            .fflags = 0,
            .data = 0,
            .udata = @intCast(id),
        };
    }

    fn submit(self: Poller, changes: []const c.Kevent) error{PollFailed}!void {
        var unused: [0]c.Kevent = .{};
        if (c.kevent(self.fd, changes.ptr, @intCast(changes.len), &unused, 0, null) < 0) return error.PollFailed;
    }

    /// A negative timeout waits indefinitely.
    pub fn wait(self: Poller, milliseconds: c_int) error{PollFailed}!?poll.Ready {
        const timeout: c.timespec = if (milliseconds < 0) undefined else .{
            .sec = @divTrunc(milliseconds, 1000),
            .nsec = @rem(milliseconds, 1000) * std.time.ns_per_ms,
        };
        var events: [1]c.Kevent = undefined;
        while (true) {
            const count = c.kevent(self.fd, &.{}, 0, &events, events.len, if (milliseconds < 0) null else &timeout);
            if (count == 0) return null;
            if (count < 0) {
                if (c.errno(count) == .INTR) continue;
                return error.PollFailed;
            }
            const event = events[0];
            return .{
                .id = @intCast(event.udata),
                .readable = event.filter == c.EVFILT.READ,
                .writable = event.filter == c.EVFILT.WRITE,
                .eof = event.flags & c.EV.EOF != 0,
                .failed = event.flags & c.EV.ERROR != 0,
            };
        }
    }
};
