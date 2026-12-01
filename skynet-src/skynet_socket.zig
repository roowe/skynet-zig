//! Socket events become PTYPE_SOCKET service messages with the upstream C layout.
const std = @import("std");
const c = std.c;
const runtime = @import("skynet_server.zig");
const net = @import("socket_server.zig");
const mq = @import("skynet_mq.zig");
const Allocator = std.mem.Allocator;

extern "c" fn strerror(c_int) [*:0]const u8;

pub const Message = extern struct {
    type: c_int,
    id: c_int,
    ud: c_int,
    buffer: ?*anyopaque,
};

// The original unpacker reads the packed source address after a UDP payload.
export fn skynet_socket_udp_address(message: *const Message, size: *c_int) ?[*]const u8 {
    if (message.type != 6 or message.ud < 0) return null;
    const data: [*]const u8 = @ptrCast(message.buffer orelse return null);
    const address = data + @as(usize, @intCast(message.ud));
    size.* = switch (address[0]) {
        1 => 7,
        2 => 19,
        else => return null,
    };
    return address;
}

const SendBuffer = extern struct {
    id: c_int,
    type: c_int,
    buffer: ?*const anyopaque,
    sz: usize,
};
const buffer_memory = 0;
const buffer_rawpointer = 2;

pub fn encode(event: net.Event) Allocator.Error!mq.Envelope {
    var address_text: [128]u8 = undefined;
    const text: []const u8 = switch (event.kind) {
        .listen, .open => |address| net.formatAddress(&address_text, address, false),
        .started => "start",
        .transferred => "transfer",
        .binding => "binding",
        .accept => |accepted| net.formatAddress(&address_text, accepted.address, true),
        .failed => |err| blk: {
            const description = std.mem.span(strerror(@backingInt(err)));
            break :blk description[0..@min(description.len, 128)];
        },
        else => "",
    };
    const size = @sizeOf(Message) + text.len;
    const allocation = c.malloc(size) orelse return error.OutOfMemory;
    errdefer c.free(allocation);
    const bytes: [*]u8 = @ptrCast(allocation);
    @memset(bytes[0..@sizeOf(Message)], 0);
    @memcpy(bytes[@sizeOf(Message)..size], text);
    const header: *Message = @ptrCast(@alignCast(allocation));
    header.id = event.id;
    switch (event.kind) {
        .data => |data| {
            header.type = 1;
            header.ud = @intCast(data.len);
            header.buffer = c.malloc(data.len) orelse return error.OutOfMemory;
            const buffer: [*]u8 = @ptrCast(header.buffer.?);
            @memcpy(buffer[0..data.len], data.allocation[0..data.len]);
        },
        .listen => |address| {
            header.type = 2;
            header.ud = address.getPort();
        },
        .open, .started, .transferred, .binding => header.type = 2,
        .close => header.type = 3,
        .accept => |accepted| {
            header.type = 4;
            header.ud = accepted.id;
        },
        .failed => header.type = 5,
    }
    return .{
        .message = .{ .source = 0, .session = 0, .protocol = 6, .payload = bytes[0..size] },
        .storage = .libc,
        .socket_buffer = header.buffer,
    };
}

export fn skynet_socket_listen(context: *runtime.CContext, host: ?[*:0]const u8, port: c_int, backlog: c_int) c_int {
    if (port < 0 or port > std.math.maxInt(u16) or backlog < 0) return -1;
    const ip = if (host) |name| std.mem.span(name) else "";
    const address: net.Address = if (ip.len == 0)
        .{ .ip4 = .unspecified(@intCast(port)) }
    else
        net.Address.parse(ip, @intCast(port)) catch return -1;
    return runtime.socketService(context).listenSocket(context, address, @intCast(backlog)) catch -1;
}

export fn skynet_socket_connect(context: *runtime.CContext, host: [*:0]const u8, port: c_int) c_int {
    if (port < 0 or port > std.math.maxInt(u16)) return -1;
    const address = net.Address.parse(std.mem.span(host), @intCast(port)) catch return -1;
    return runtime.socketService(context).connectSocket(context, address) catch -1;
}

export fn skynet_socket_start(context: *runtime.CContext, id: c_int) void {
    runtime.socketService(context).startSocket(context, id);
}

export fn skynet_socket_sendbuffer(context: ?*runtime.CContext, buffer: *const SendBuffer) c_int {
    return sendBuffer(context, buffer, false);
}

export fn skynet_socket_sendbuffer_lowpriority(context: ?*runtime.CContext, buffer: *const SendBuffer) c_int {
    return sendBuffer(context, buffer, true);
}

fn sendBuffer(context: ?*runtime.CContext, buffer: *const SendBuffer, low_priority: bool) c_int {
    defer if (buffer.type == buffer_memory) c.free(@constCast(buffer.buffer));
    if (buffer.type != buffer_memory and buffer.type != buffer_rawpointer) return -1;
    if (buffer.sz > std.math.maxInt(isize)) return -1;
    const bytes = if (buffer.buffer) |ptr|
        @as([*]const u8, @ptrCast(ptr))[0..buffer.sz]
    else if (buffer.sz == 0)
        ""
    else
        return -1;
    const owner = context orelse return -1;
    runtime.socketService(owner).sendSocket(owner, buffer.id, bytes, low_priority) catch return -1;
    return 0;
}

export fn skynet_socket_bind(context: *runtime.CContext, fd: c_int) c_int {
    return runtime.socketService(context).bindSocket(context, fd) catch -1;
}

export fn skynet_socket_pause(context: *runtime.CContext, id: c_int) void {
    runtime.socketService(context).pauseSocket(context, id);
}

export fn skynet_socket_nodelay(context: *runtime.CContext, id: c_int) void {
    runtime.socketService(context).nodelaySocket(context, id);
}

export fn skynet_socket_close(context: *runtime.CContext, id: c_int) void {
    runtime.socketService(context).closeSocket(context, id, false);
}

export fn skynet_socket_shutdown(context: *runtime.CContext, id: c_int) void {
    runtime.socketService(context).closeSocket(context, id, true);
}
