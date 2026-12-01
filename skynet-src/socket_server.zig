//! Nonblocking TCP sockets and ownership of their descriptors and buffers.
//! The caller serializes socket operations. Poller.wait may run on another thread.
const builtin = @import("builtin");
const std = @import("std");
const c = std.c;
const poll = @import("socket_poll.zig");
const Allocator = std.mem.Allocator;
const info = @import("socket_info.zig");
const List = std.DoublyLinkedList;

pub const Address = std.Io.net.IpAddress;
pub const Poller = poll.Poller;
pub const wake_id = 0;
pub const read_chunk = 4096;
pub const Error = Allocator.Error || error{ PollFailed, SocketFailed, SocketIdsExhausted, UnknownSocket, InvalidState };

extern "c" fn inet_ntop(family: c_int, source: *const anyopaque, dest: [*]u8, len: c.socklen_t) ?[*:0]const u8;

/// Skynet appends ":port" to inet_ntop output, including for IPv6 peers.
pub fn formatAddress(buffer: *[128]u8, address: Address, with_port: bool) []const u8 {
    const ip = switch (address) {
        .ip4 => |v| inet_ntop(c.AF.INET, &v.bytes, buffer, buffer.len),
        .ip6 => |v| inet_ntop(c.AF.INET6, &v.bytes, buffer, buffer.len),
    };
    const len = std.mem.len(ip.?);
    if (!with_port) return buffer[0..len];
    const port = std.mem.printSentinel(buffer[len..], ":{d}", .{address.getPort()}, 0) catch unreachable;
    return buffer[0 .. len + port.len];
}

pub const Event = struct {
    owner: u32,
    id: i32,
    kind: union(enum) {
        listen: Address,
        open: Address,
        started,
        transferred,
        binding,
        accept: struct { id: i32, address: Address },
        data: struct { allocation: []u8, len: usize },
        close,
        failed: c.E,
    },

    pub fn deinit(self: Event, allocator: Allocator) void {
        if (self.kind == .data) allocator.free(self.kind.data.allocation);
    }
};

const State = enum { bound, listening, accepted, connecting, connecting_closing, stream, closing };
const Write = struct {
    node: List.Node = .{},
    bytes: []u8,
    offset: usize = 0,
};
const Socket = struct {
    fd: c.fd_t,
    owner: u32,
    state: State,
    writes: List = .{},
    low_writes: List = .{},
    paused: bool = false,
    descriptor: enum { tcp, bound_stream, bound_input } = .tcp,
    read_count: u64 = 0,
    write_count: u64 = 0,
    read_tick: u64 = 0,
    write_tick: u64 = 0,
    queued_bytes: usize = 0,

    fn hasWrites(self: *const Socket) bool {
        return self.writes.first != null or self.low_writes.first != null;
    }

    fn deinit(self: *Socket, allocator: Allocator) void {
        _ = c.close(self.fd);
        while (self.writes.popFirst() orelse self.low_writes.popFirst()) |node| {
            const write: *Write = @fieldParentPtr("node", node);
            allocator.free(write.bytes);
            allocator.destroy(write);
        }
    }
};

pub const SocketServer = struct {
    allocator: Allocator,
    poller: Poller,
    wake_pipe: [2]c.fd_t,
    sockets: std.AutoArrayHashMapUnmanaged(i32, Socket) = .empty,
    next_id: u32 = 1,
    tick: u64 = 0,

    pub fn init(allocator: Allocator) Error!SocketServer {
        const poller = try Poller.init();
        errdefer poller.deinit();
        var pipe: [2]c.fd_t = undefined;
        if (c.pipe(&pipe) < 0) return error.SocketFailed;
        errdefer {
            for (pipe) |fd| _ = c.close(fd);
        }
        for (pipe) |fd| try configureFd(fd);
        try poller.add(pipe[0], wake_id, .{});
        return .{ .allocator = allocator, .poller = poller, .wake_pipe = pipe };
    }

    pub fn deinit(self: *SocketServer) void {
        while (self.sockets.count() != 0) self.removeAt(self.sockets.count() - 1);
        self.sockets.deinit(self.allocator);
        for (self.wake_pipe) |fd| _ = c.close(fd);
        self.poller.deinit();
    }

    pub fn isEmpty(self: *const SocketServer) bool {
        return self.sockets.count() == 0;
    }

    /// Wake a blocked poller during shutdown. The pipe stays open until join.
    pub fn wake(self: *const SocketServer) void {
        while (c.write(self.wake_pipe[1], &.{1}, 1) < 0) {
            switch (c.errno(-1)) {
                .INTR => continue,
                .AGAIN => return,
                else => unreachable,
            }
        }
    }

    pub fn owns(self: *const SocketServer, owner: u32, id: i32) bool {
        const socket = self.sockets.get(id) orelse return false;
        return socket.owner == owner;
    }

    pub fn snapshot(self: *const SocketServer) Allocator.Error!?*info.Info {
        var head: ?*info.Info = null;
        errdefer info.socket_info_release(head);
        for (self.sockets.keys(), self.sockets.values()) |id, socket| {
            const kind: info.Info.Kind = switch (socket.state) {
                .listening => .listen,
                .stream => if (socket.descriptor == .tcp) .tcp else .bound,
                .closing => .closing,
                else => continue,
            };
            const node: *info.Info = @ptrCast(@alignCast(c.malloc(@sizeOf(info.Info)) orelse return error.OutOfMemory));
            node.* = .{
                .id = id,
                .type = kind,
                .@"opaque" = socket.owner,
                .read = socket.read_count,
                .write = socket.write_count,
                .wbuffer = @intCast(socket.queued_bytes),
                .rtime = socket.read_tick,
                .wtime = socket.write_tick,
                .reading = @intFromBool(!socket.paused and socket.state != .closing),
                .writing = @intFromBool(socket.hasWrites()),
                .name = @splat(0),
                .next = head,
            };
            head = node;
            if (socket.descriptor == .tcp) {
                const address = socketAddress(socket.fd, socket.state != .listening) catch continue;
                _ = formatAddress(&node.name, address, true);
            }
        }
        return head;
    }

    /// A bound listener and an accepted stream start polling on explicit activation.
    pub fn listen(self: *SocketServer, owner: u32, address: Address, backlog: u31) Error!Event {
        const raw = RawAddress.init(address);
        const fd = try openSocket(raw.family());
        errdefer _ = c.close(fd);
        try setOption(fd, c.SO.REUSEADDR, 1);
        if (c.bind(fd, raw.ptr(), raw.len()) < 0 or c.listen(fd, backlog) < 0) return error.SocketFailed;
        const local = try socketAddress(fd, false);
        const id = try self.track(.{ .fd = fd, .owner = owner, .state = .bound });
        return .{ .owner = owner, .id = id, .kind = .{ .listen = local } };
    }

    pub fn connect(self: *SocketServer, owner: u32, address: Address) Error!i32 {
        const raw = RawAddress.init(address);
        const fd = try openSocket(raw.family());
        errdefer _ = c.close(fd);
        switch (c.errno(c.connect(fd, raw.ptr(), raw.len()))) {
            .SUCCESS, .INPROGRESS, .INTR => {},
            else => return error.SocketFailed,
        }
        const id = try self.track(.{ .fd = fd, .owner = owner, .state = .connecting });
        errdefer _ = self.sockets.swapRemove(id);
        try self.poller.add(fd, id, .{ .write = true });
        return id;
    }

    /// Keep the caller's descriptor open when the service retires.
    pub fn bindFd(self: *SocketServer, owner: u32, original: c.fd_t) Error!Event {
        const id = try self.reserveId();
        const fd = c.fcntl(original, c.F.DUPFD_CLOEXEC, @as(c_int, 0));
        if (fd < 0) return .{ .owner = owner, .id = id, .kind = .{ .failed = c.errno(fd) } };
        errdefer _ = c.close(fd);
        self.poller.add(fd, id, .{}) catch {
            const failure = c.errno(-1);
            _ = c.close(fd);
            return .{ .owner = owner, .id = id, .kind = .{ .failed = failure } };
        };
        errdefer self.poller.remove(fd);
        try configureFd(fd);
        var socket_type: c_int = undefined;
        var len: c.socklen_t = @sizeOf(c_int);
        const stream = c.getsockopt(fd, c.SOL.SOCKET, c.SO.TYPE, &socket_type, &len) == 0 and socket_type == c.SOCK.STREAM;
        if (stream and builtin.os.tag == .macos) try setOption(fd, c.SO.NOSIGPIPE, 1);
        try self.sockets.put(self.allocator, id, .{ .fd = fd, .owner = owner, .state = .stream, .descriptor = if (stream) .bound_stream else .bound_input });
        return .{ .owner = owner, .id = id, .kind = .binding };
    }

    pub fn start(self: *SocketServer, owner: u32, id: i32) Error!?Event {
        const socket = self.sockets.getPtr(id) orelse return error.UnknownSocket;
        const kind: @FieldType(Event, "kind") = switch (socket.state) {
            .bound, .accepted => blk: {
                try self.poller.add(socket.fd, id, .{});
                socket.state = if (socket.state == .bound) .listening else .stream;
                break :blk .started;
            },
            .stream, .listening => blk: {
                if (socket.paused) try self.poller.set(socket.fd, id, .{ .write = socket.hasWrites() });
                socket.paused = false;
                if (socket.state == .listening or socket.descriptor != .tcp) return null;
                break :blk .transferred;
            },
            else => return error.InvalidState,
        };
        socket.owner = owner;
        return .{ .id = id, .owner = owner, .kind = kind };
    }

    pub fn pause(self: *SocketServer, id: i32) Error!void {
        const socket = self.sockets.getPtr(id) orelse return;
        if ((socket.state == .stream or socket.state == .listening) and !socket.paused) {
            try self.poller.set(socket.fd, id, .{ .read = false, .write = socket.hasWrites() });
            socket.paused = true;
        }
    }

    pub fn nodelay(self: *SocketServer, id: i32) void {
        const socket = self.sockets.get(id) orelse return;
        const on: c_int = 1;
        _ = c.setsockopt(socket.fd, c.IPPROTO.TCP, c.TCP.NODELAY, &on, @sizeOf(c_int));
    }

    /// Queue a copy for writing. Partial writes keep their offset and order.
    pub fn send(self: *SocketServer, id: i32, bytes: []const u8, low_priority: bool) Error!void {
        const socket = self.sockets.getPtr(id) orelse return error.UnknownSocket;
        if (socket.state != .stream and socket.state != .connecting) return error.InvalidState;
        if (socket.descriptor == .bound_input) return error.InvalidState;
        if (bytes.len == 0) return;
        const write = try self.allocator.create(Write);
        errdefer self.allocator.destroy(write);
        write.* = .{ .bytes = try self.allocator.dupe(u8, bytes) };
        errdefer self.allocator.free(write.bytes);

        if (socket.state == .stream and !socket.hasWrites()) {
            try self.poller.set(socket.fd, id, .{ .read = !socket.paused, .write = true });
        }
        const queue = if (low_priority and socket.hasWrites()) &socket.low_writes else &socket.writes;
        queue.append(&write.node);
        socket.queued_bytes += bytes.len;
    }

    /// Graceful close drains queued writes, waiting for a pending connect if needed.
    pub fn close(self: *SocketServer, id: i32, shutdown: bool) Error!?Event {
        const socket = self.sockets.getPtr(id) orelse return error.UnknownSocket;
        if (!shutdown and socket.hasWrites()) {
            switch (socket.state) {
                .connecting => {
                    socket.state = .connecting_closing;
                    return null;
                },
                .stream => {
                    try self.poller.set(socket.fd, id, .{ .read = false, .write = true });
                    socket.state = .closing;
                    return null;
                },
                .connecting_closing, .closing => return null,
                else => {},
            }
        }
        return self.finish(id, .SUCCESS);
    }

    pub fn retire(self: *SocketServer, owner: u32) void {
        var index = self.sockets.count();
        while (index > 0) {
            index -= 1;
            if (self.sockets.values()[index].owner == owner) self.removeAt(index);
        }
    }

    /// Process one readiness record. A closed socket's ID is never reused.
    pub fn handle(self: *SocketServer, ready: poll.Ready) Error!?Event {
        const socket = self.sockets.getPtr(ready.id) orelse return null;
        switch (socket.state) {
            .bound, .accepted => unreachable,
            .listening => {
                if (socket.paused) return null;
                if (ready.eof or ready.failed) {
                    return self.finish(ready.id, try socketError(socket.fd));
                }
                return self.accept(ready.id, socket.fd, socket.owner);
            },
            .connecting, .connecting_closing => {
                const failure = try socketError(socket.fd);
                if (failure != .SUCCESS) return self.finish(ready.id, failure);
                if (socket.state == .connecting_closing) {
                    socket.state = .closing;
                    return self.streamReady(socket, ready);
                }
                const peer = socketAddress(socket.fd, true) catch return self.finish(ready.id, c.errno(-1));
                try self.poller.set(socket.fd, ready.id, .{ .write = socket.hasWrites() });
                socket.state = .stream;
                return .{ .id = ready.id, .owner = socket.owner, .kind = .{ .open = peer } };
            },
            .stream, .closing => return self.streamReady(socket, ready),
        }
    }

    fn accept(self: *SocketServer, id: i32, listener: c.fd_t, owner: u32) Error!?Event {
        var raw: c.sockaddr.storage = undefined;
        var len: c.socklen_t = @sizeOf(c.sockaddr.storage);
        const fd = c.accept(listener, @ptrCast(&raw), &len);
        if (fd < 0) return switch (c.errno(fd)) {
            .INTR, .AGAIN, .CONNABORTED => null,
            else => |failure| self.finish(id, failure),
        };
        errdefer _ = c.close(fd);
        try configureStream(fd);
        const child = try self.track(.{ .fd = fd, .owner = owner, .state = .accepted });
        const listening = self.sockets.getPtr(id).?;
        listening.read_count += 1;
        listening.read_tick = self.tick;
        return .{ .id = id, .owner = owner, .kind = .{ .accept = .{ .id = child, .address = decodeAddress(&raw) } } };
    }

    fn streamReady(self: *SocketServer, socket: *Socket, ready: poll.Ready) Error!?Event {
        if (ready.writable and socket.hasWrites()) {
            const failure = self.writeOne(socket);
            if (failure != .SUCCESS) return self.finish(ready.id, failure);
            if (!socket.hasWrites()) {
                if (socket.state == .closing) return self.finish(ready.id, .SUCCESS);
                try self.poller.set(socket.fd, ready.id, .{ .read = !socket.paused });
            }
        }

        if (socket.paused and socket.state == .stream and !ready.failed) return null;
        if (socket.state == .stream and (ready.readable or ready.eof)) {
            const allocation = try self.allocator.alloc(u8, read_chunk);
            const size = c.read(socket.fd, allocation.ptr, allocation.len);
            if (size > 0) {
                socket.read_count += @intCast(size);
                socket.read_tick = self.tick;
                return .{
                    .id = ready.id,
                    .owner = socket.owner,
                    .kind = .{ .data = .{ .allocation = allocation, .len = @intCast(size) } },
                };
            }
            const failure = c.errno(size);
            self.allocator.free(allocation);
            if (size == 0) return self.finish(ready.id, .SUCCESS);
            switch (failure) {
                .INTR, .AGAIN => {},
                else => return self.finish(ready.id, failure),
            }
        }
        if (ready.failed or ready.eof) return self.finish(ready.id, try socketError(socket.fd));
        return null;
    }

    fn writeOne(self: *SocketServer, socket: *Socket) c.E {
        const queue = if (socket.writes.first != null) &socket.writes else &socket.low_writes;
        const write: *Write = @fieldParentPtr("node", queue.first.?);
        const remaining = write.bytes[write.offset..];
        const flags = if (builtin.os.tag == .linux) c.MSG.NOSIGNAL else 0;
        const size = c.send(socket.fd, remaining.ptr, remaining.len, flags);
        if (size < 0) return switch (c.errno(size)) {
            .INTR, .AGAIN => .SUCCESS,
            else => |failure| failure,
        };
        write.offset += @intCast(size);
        socket.write_count += @intCast(size);
        socket.write_tick = self.tick;
        socket.queued_bytes -= @intCast(size);
        if (write.offset == write.bytes.len) {
            queue.remove(&write.node);
            self.allocator.free(write.bytes);
            self.allocator.destroy(write);
        } else if (size > 0 and queue == &socket.low_writes) {
            queue.remove(&write.node);
            socket.writes.prepend(&write.node);
        }
        return .SUCCESS;
    }

    fn reserveId(self: *SocketServer) Error!i32 {
        if (self.next_id > std.math.maxInt(i32)) return error.SocketIdsExhausted;
        const id: i32 = @intCast(self.next_id);
        self.next_id += 1;
        return id;
    }

    fn track(self: *SocketServer, socket: Socket) Error!i32 {
        const id = try self.reserveId();
        try self.sockets.put(self.allocator, id, socket);
        return id;
    }

    fn finish(self: *SocketServer, id: i32, failure: c.E) Event {
        const index = self.sockets.getIndex(id).?;
        const owner = self.sockets.values()[index].owner;
        self.removeAt(index);
        return .{ .id = id, .owner = owner, .kind = if (failure == .SUCCESS) .close else .{ .failed = failure } };
    }

    fn removeAt(self: *SocketServer, index: usize) void {
        const socket = &self.sockets.values()[index];
        if (socket.descriptor != .tcp) self.poller.remove(socket.fd);
        socket.deinit(self.allocator);
        self.sockets.swapRemoveAt(index);
    }
};

const RawAddress = union(enum) {
    ip4: c.sockaddr.in,
    ip6: c.sockaddr.in6,

    fn init(address: Address) RawAddress {
        return switch (address) {
            .ip4 => |ip| .{ .ip4 = .{ .addr = @bitCast(ip.bytes), .port = std.mem.nativeToBig(u16, ip.port) } },
            .ip6 => |ip| blk: {
                var raw: c.sockaddr.in6 = .{
                    .family = c.AF.INET6,
                    .port = std.mem.nativeToBig(u16, ip.port),
                    .flowinfo = ip.flow,
                    .addr = ip.bytes,
                    .scope_id = ip.interface.index,
                };
                if (builtin.os.tag == .macos) raw.len = @sizeOf(c.sockaddr.in6);
                break :blk .{ .ip6 = raw };
            },
        };
    }

    fn ptr(self: *const RawAddress) *const c.sockaddr {
        return switch (self.*) {
            .ip4 => @ptrCast(&self.ip4),
            .ip6 => @ptrCast(&self.ip6),
        };
    }

    fn family(self: RawAddress) u32 {
        return if (self == .ip4) c.AF.INET else c.AF.INET6;
    }

    fn len(self: RawAddress) c.socklen_t {
        return if (self == .ip4) @sizeOf(c.sockaddr.in) else @sizeOf(c.sockaddr.in6);
    }
};

fn socketAddress(fd: c.fd_t, peer: bool) Error!Address {
    var raw: c.sockaddr.storage = undefined;
    var len: c.socklen_t = @sizeOf(c.sockaddr.storage);
    const result = if (peer) c.getpeername(fd, @ptrCast(&raw), &len) else c.getsockname(fd, @ptrCast(&raw), &len);
    if (result < 0) return error.SocketFailed;
    return decodeAddress(&raw);
}

fn decodeAddress(raw: *const c.sockaddr.storage) Address {
    return switch (raw.family) {
        c.AF.INET => blk: {
            const ip: *const c.sockaddr.in = @ptrCast(raw);
            break :blk .{ .ip4 = .{ .bytes = @bitCast(ip.addr), .port = std.mem.bigToNative(u16, ip.port) } };
        },
        c.AF.INET6 => blk: {
            const ip: *const c.sockaddr.in6 = @ptrCast(raw);
            break :blk .{ .ip6 = .{
                .bytes = ip.addr,
                .port = std.mem.bigToNative(u16, ip.port),
                .flow = ip.flowinfo,
                .interface = .{ .index = ip.scope_id },
            } };
        },
        else => unreachable,
    };
}

fn openSocket(family: u32) Error!c.fd_t {
    const fd = c.socket(family, c.SOCK.STREAM, c.IPPROTO.TCP);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);
    try configureStream(fd);
    return fd;
}

fn configureStream(fd: c.fd_t) Error!void {
    try configureFd(fd);
    if (builtin.os.tag == .macos) try setOption(fd, c.SO.NOSIGPIPE, 1);
}

fn configureFd(fd: c.fd_t) Error!void {
    const flags = c.fcntl(fd, c.F.GETFL);
    const nonblocking: c_int = @bitCast(c.O{ .NONBLOCK = true });
    if (flags < 0 or c.fcntl(fd, c.F.SETFL, flags | nonblocking) < 0 or
        c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return error.SocketFailed;
}

fn setOption(fd: c.fd_t, option: u32, value: c_int) Error!void {
    if (c.setsockopt(fd, c.SOL.SOCKET, option, &value, @sizeOf(c_int)) < 0) return error.SocketFailed;
}

fn socketError(fd: c.fd_t) Error!c.E {
    var value: c_int = undefined;
    var len: c.socklen_t = @sizeOf(c_int);
    if (c.getsockopt(fd, c.SOL.SOCKET, c.SO.ERROR, &value, &len) < 0) return error.SocketFailed;
    return @fromBackingInt(@intCast(value));
}

fn nextEvent(server: *SocketServer) !Event {
    for (0..8192) |_| {
        const ready = (try server.poller.wait(2000)) orelse return error.SocketTestTimeout;
        if (try server.handle(ready)) |event| return event;
    }
    return error.SocketTestPollLimit;
}

fn expectClosed(fd: c.fd_t) !void {
    try std.testing.expectEqual(c.E.BADF, c.errno(c.fcntl(fd, c.F.GETFD)));
}

test "loopback TCP drains partial FIFO writes and reads before reclaiming both sockets" {
    const allocator = std.testing.allocator;
    var server = try SocketServer.init(allocator);
    defer server.deinit();
    const listening = try server.listen(10, .{ .ip4 = .loopback(0) }, 8);
    const listener = listening.id;
    _ = try server.start(10, listener);
    const address = listening.kind.listen;
    try std.testing.expect(address.getPort() != 0);
    const client = try server.connect(20, address);

    var accepted: ?i32 = null;
    var connected = false;
    for (0..2) |_| {
        const event = try nextEvent(&server);
        defer event.deinit(allocator);
        switch (event.kind) {
            .open => {
                try std.testing.expectEqual(client, event.id);
                try std.testing.expectEqual(20, event.owner);
                connected = true;
            },
            .accept => |child| {
                try std.testing.expectEqual(listener, event.id);
                try std.testing.expectEqual(10, event.owner);
                accepted = child.id;
            },
            else => return error.UnexpectedSocketEvent,
        }
    }
    try std.testing.expect(connected);
    const peer = accepted.?;
    const client_fd = server.sockets.get(client).?.fd;
    server.nodelay(client);
    var nodelay: c_int = 0;
    var option_len: c.socklen_t = @sizeOf(c_int);
    try std.testing.expectEqual(0, c.getsockopt(client_fd, c.IPPROTO.TCP, c.TCP.NODELAY, &nodelay, &option_len));
    try std.testing.expect(nodelay != 0);
    const peer_fd = server.sockets.get(peer).?.fd;
    const listener_fd = server.sockets.get(listener).?.fd;
    try setOption(client_fd, c.SO.SNDBUF, 4096);

    const payload = try allocator.alloc(u8, 512 * 1024 + 17);
    defer allocator.free(payload);
    for (payload, 0..) |*byte, index| byte.* = @truncate(index *% 17);
    const split = payload.len - 17;
    try server.send(client, payload[0..split], false);
    try server.send(client, payload[split..], false);

    // The accepted fd is still inactive, so the first readiness is for the writer.
    const writable = (try server.poller.wait(2000)) orelse return error.SocketTestTimeout;
    try std.testing.expectEqual(client, writable.id);
    try std.testing.expect(writable.writable);
    try std.testing.expectEqual(null, try server.handle(writable));
    const pending: *Write = @fieldParentPtr("node", server.sockets.get(client).?.writes.first.?);
    try std.testing.expect(pending.offset > 0 and pending.offset < split);

    const peer_open = (try server.start(10, peer)).?;
    try std.testing.expectEqual(peer, peer_open.id);
    try std.testing.expectEqual(null, try server.close(client, false));
    var received: usize = 0;
    var reads: usize = 0;
    var client_closed = false;
    var peer_closed = false;
    while (!client_closed or !peer_closed) {
        const event = try nextEvent(&server);
        defer event.deinit(allocator);
        switch (event.kind) {
            .data => |data| {
                try std.testing.expectEqual(peer, event.id);
                try std.testing.expect(data.len <= read_chunk and received + data.len <= payload.len);
                try std.testing.expectEqualSlices(u8, payload[received..][0..data.len], data.allocation[0..data.len]);
                received += data.len;
                reads += 1;
            },
            .close => {
                if (event.id == peer) {
                    try std.testing.expect(!peer_closed);
                    try expectClosed(peer_fd);
                    peer_closed = true;
                } else {
                    try std.testing.expectEqual(client, event.id);
                    try std.testing.expect(!client_closed);
                    try expectClosed(client_fd);
                    client_closed = true;
                }
            },
            else => return error.UnexpectedSocketEvent,
        }
    }
    try std.testing.expect(reads > 1);
    try std.testing.expectEqual(payload.len, received);

    // Retirement also releases writes that never reached the kernel.
    const abandoned = try server.connect(20, address);
    const abandoned_fd = server.sockets.get(abandoned).?.fd;
    try server.send(abandoned, payload, false);
    server.retire(20);
    try expectClosed(abandoned_fd);
    try std.testing.expectEqual(null, try server.handle(.{ .id = abandoned, .writable = true }));

    server.retire(10);
    try expectClosed(listener_fd);
    try std.testing.expect(server.isEmpty());
}

test "graceful close drains both write priorities queued before connect completes" {
    const allocator = std.testing.allocator;
    var server = try SocketServer.init(allocator);
    defer server.deinit();
    const listening = try server.listen(10, .{ .ip4 = .loopback(0) }, 8);
    const listener = listening.id;
    _ = try server.start(10, listener);
    const client = try server.connect(20, listening.kind.listen);
    const payload = "first,high,low";
    try server.send(client, "first,", true);
    try server.send(client, "low", true);
    try server.send(client, "high,", false);
    try std.testing.expectEqual(null, try server.close(client, false));
    try std.testing.expectError(error.InvalidState, server.send(client, "late", false));

    var peer: ?i32 = null;
    var received: usize = 0;
    var client_closed = false;
    var peer_closed = false;
    while (!client_closed or !peer_closed) {
        const event = try nextEvent(&server);
        defer event.deinit(allocator);
        switch (event.kind) {
            .accept => |child| {
                try std.testing.expectEqual(listener, event.id);
                try std.testing.expectEqual(null, peer);
                peer = child.id;
                _ = try server.start(10, child.id);
            },
            .data => |data| {
                try std.testing.expectEqual(peer.?, event.id);
                try std.testing.expect(received + data.len <= payload.len);
                try std.testing.expectEqualSlices(u8, payload[received..][0..data.len], data.allocation[0..data.len]);
                received += data.len;
            },
            .close => {
                if (event.id == client) {
                    try std.testing.expect(!client_closed);
                    client_closed = true;
                } else {
                    try std.testing.expectEqual(peer.?, event.id);
                    try std.testing.expect(!peer_closed);
                    peer_closed = true;
                }
            },
            else => return error.UnexpectedSocketEvent,
        }
    }
    try std.testing.expectEqual(payload.len, received);
}

test "a refused nonblocking connect reports failure and releases its descriptor" {
    var server = try SocketServer.init(std.testing.allocator);
    defer server.deinit();

    const address = blk: {
        const reserved = try openSocket(c.AF.INET);
        defer _ = c.close(reserved);
        const raw = RawAddress.init(.{ .ip4 = .loopback(0) });
        if (c.bind(reserved, raw.ptr(), raw.len()) < 0) return error.SocketFailed;
        break :blk try socketAddress(reserved, false);
    };

    const id = server.connect(20, address) catch |err| {
        try std.testing.expectEqual(error.SocketFailed, err);
        try std.testing.expect(server.isEmpty());
        return;
    };
    const fd = server.sockets.get(id).?.fd;
    const event = try nextEvent(&server);
    defer event.deinit(std.testing.allocator);
    try std.testing.expectEqual(id, event.id);
    try std.testing.expectEqual(20, event.owner);
    try std.testing.expectEqual(c.E.CONNREFUSED, event.kind.failed);
    try expectClosed(fd);
    try std.testing.expect(server.isEmpty());
}

test "a connect that loses its peer reports a socket event" {
    var server = try SocketServer.init(std.testing.allocator);
    defer server.deinit();

    const fd = try openSocket(c.AF.INET);
    const id = server.track(.{ .fd = fd, .owner = 20, .state = .connecting }) catch |err| {
        _ = c.close(fd);
        return err;
    };
    const event = (try server.handle(.{ .id = id, .writable = true })).?;
    try std.testing.expectEqual(id, event.id);
    try std.testing.expectEqual(20, event.owner);
    try std.testing.expectEqual(c.E.NOTCONN, event.kind.failed);
    try expectClosed(fd);
}

test "the wake pipe interrupts polling and teardown closes its descriptors and a live listener" {
    var server = try SocketServer.init(std.testing.allocator);
    const descriptors = blk: {
        defer server.deinit();
        const listener = (try server.listen(5, .{ .ip4 = .loopback(0) }, 8)).id;
        _ = try server.start(5, listener);
        try std.testing.expectEqual(null, try server.poller.wait(0));
        server.wake();
        const ready = (try server.poller.wait(2000)) orelse return error.SocketTestTimeout;
        try std.testing.expectEqual(wake_id, ready.id);
        break :blk [_]c.fd_t{ server.poller.fd, server.wake_pipe[0], server.wake_pipe[1], server.sockets.get(listener).?.fd };
    };
    for (descriptors) |fd| try expectClosed(fd);
}

test "pausing and retiring a bound input preserves unread data and the caller's fd" {
    const allocator = std.testing.allocator;
    var server = try SocketServer.init(allocator);
    defer server.deinit();
    var pipe: [2]c.fd_t = undefined;
    if (c.pipe(&pipe) < 0) return error.SocketFailed;
    defer for (pipe) |fd| {
        _ = c.close(fd);
    };
    const bound = try server.bindFd(10, pipe[0]);
    try std.testing.expect(bound.kind == .binding);
    try server.pause(bound.id);
    try std.testing.expectEqual(1, c.write(pipe[1], "a", 1));
    try std.testing.expectEqual(null, try server.handle(.{ .id = bound.id, .readable = true }));
    try std.testing.expectEqual(null, try server.poller.wait(0));
    _ = try server.start(10, bound.id);
    const event = try nextEvent(&server);
    defer event.deinit(allocator);
    try std.testing.expectEqualStrings("a", event.kind.data.allocation[0..event.kind.data.len]);
    server.retire(10);
    try std.testing.expectEqual(1, c.write(pipe[1], "b", 1));
    try std.testing.expectEqual(null, try server.poller.wait(0));
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(1, c.read(pipe[0], &byte, 1));
    try std.testing.expectEqualStrings("b", &byte);
}
