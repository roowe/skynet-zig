//! Single-threaded service registration, message dispatch and retirement.
const std = @import("std");
const handle = @import("skynet_handle.zig");
const mq = @import("skynet_mq.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const Message = mq.Message;

pub const CContext = opaque {};
pub const CInit = *const fn (*anyopaque, *CContext, ?[*:0]const u8) callconv(.c) c_int;
pub const CRelease = *const fn (*anyopaque) callconv(.c) void;
const CCallback = *const fn (*CContext, ?*anyopaque, c_int, c_int, u32, ?*const anyopaque, usize) callconv(.c) c_int;
const tag_dontcopy = 0x10000;
const tag_allocsession = 0x20000;
const max_c_payload = std.math.maxInt(usize) >> 8;
threadlocal var active_server: ?*Server = null;
threadlocal var current_handle: u32 = std.math.maxInt(u32);

/// Keep the server at the same address from the first spawn through teardown.
pub const Server = struct {
    /// The callback borrows the message and its payload until it returns.
    /// It may spawn, send or retire services, including itself.
    /// Call `dispatchOne` and `deinit` only outside a running callback.
    pub const Callback = *const fn (*Server, u32, ?*anyopaque, Message) void;
    pub const SendError = Allocator.Error || error{UnknownHandle};
    const SpawnError = Allocator.Error || error{HandleExhausted};

    const Context = struct {
        server: *Server,
        mailbox: mq.Mailbox,
        handler: Handler,
        retired: bool = false,
    };
    const Handler = union(enum) {
        zig: struct { callback: Callback, userdata: ?*anyopaque },
        c: struct {
            instance: *anyopaque,
            release: ?CRelease,
            callback: ?CCallback = null,
            userdata: ?*anyopaque = null,
            session: c_int = 0,
            result: [10]u8 = undefined,
        },
    };
    const Handles = handle.Table(Context);

    allocator: Allocator,
    handles: Handles,
    ready: mq.ReadyQueue = .{},
    dispatching: bool = false,

    pub fn init(allocator: Allocator, harbor: u8) Server {
        return .{ .allocator = allocator, .handles = Handles.init(allocator, harbor) };
    }

    /// Drop outstanding messages and release all services without dispatching messages.
    /// Call only when no callback is running.
    pub fn deinit(self: *Server) void {
        assert(!self.dispatching);
        const previous = active_server;
        active_server = self;
        defer active_server = previous;

        var contexts = self.handles.valueIterator();
        while (contexts.next()) |entry| self.ready.scheduleIfIdle(&entry.*.mailbox);
        self.handles.clearRetainingCapacity();
        defer self.handles.deinit();
        while (self.ready.take()) |mailbox| {
            self.destroyContext(@fieldParentPtr("mailbox", mailbox));
        }
    }

    /// Keep userdata alive until retirement and the end of any running callback.
    pub fn spawn(self: *Server, callback: Callback, userdata: ?*anyopaque) SpawnError!u32 {
        const context = try self.createContext(.{ .zig = .{ .callback = callback, .userdata = userdata } });
        self.ready.activate(&context.mailbox);
        return context.mailbox.handle;
    }

    /// Takes responsibility for releasing the instance, including on initialization failure.
    /// Keep the module loaded until the runtime has released all of its instances.
    pub fn spawnC(
        self: *Server,
        instance: *anyopaque,
        initialize: CInit,
        release: ?CRelease,
        parameter: ?[*:0]const u8,
    ) (SpawnError || error{ModuleInitFailed})!u32 {
        const previous = active_server;
        active_server = self;
        defer active_server = previous;

        const context = self.createContext(.{ .c = .{ .instance = instance, .release = release } }) catch |err| {
            if (release) |release_instance| release_instance(instance);
            return err;
        };
        const service = context.mailbox.handle;
        const result = initialize(instance, @ptrCast(context), parameter);
        if (result != 0) _ = self.retire(service);
        self.ready.activate(&context.mailbox);
        if (result != 0) return error.ModuleInitFailed;
        return service;
    }

    fn createContext(self: *Server, handler: Handler) SpawnError!*Context {
        const context = try self.allocator.create(Context);
        errdefer self.allocator.destroy(context);
        const service = try self.handles.register(context);
        errdefer _ = self.handles.retire(service);
        context.* = .{
            .server = self,
            .mailbox = try mq.Mailbox.init(self.allocator, service),
            .handler = handler,
        };
        return context;
    }

    /// The caller keeps its payload. On success the mailbox owns a copy.
    pub fn send(self: *Server, destination: u32, message: Message) SendError!void {
        const context = self.handles.lookup(destination) orelse return error.UnknownHandle;
        var queued: mq.Envelope = .{ .message = message };
        if (context.handler == .c) {
            queued.storage = .libc;
            queued.message.payload = try copyCPayload(message.payload);
        } else {
            queued.message.payload = try self.allocator.dupe(u8, message.payload);
        }
        errdefer self.freePayload(queued);
        try self.ready.send(&context.mailbox, queued);
    }

    /// Invalidate the handle immediately. The dispatcher reclaims the mailbox
    /// once it owns it and any running callback has returned.
    pub fn retire(self: *Server, service: u32) bool {
        const context = self.handles.retire(service) orelse return false;
        context.retired = true;
        self.ready.scheduleIfIdle(&context.mailbox);
        return true;
    }

    /// Deliver one message in ready-queue order. False means there is no
    /// message to deliver after empty and retired mailboxes are processed.
    /// Call only when no callback is running.
    pub fn dispatchOne(self: *Server) bool {
        assert(!self.dispatching);
        self.dispatching = true;
        defer self.dispatching = false;
        const previous = active_server;
        active_server = self;
        defer active_server = previous;

        while (self.ready.take()) |mailbox| {
            const context: *Context = @fieldParentPtr("mailbox", mailbox);
            if (context.retired) {
                self.destroyContext(context);
                continue;
            }

            const queued = mailbox.pop() orelse continue;
            self.deliver(context, queued);
            if (context.retired) {
                self.destroyContext(context);
            } else {
                self.ready.requeue(mailbox);
            }
            return true;
        }
        return false;
    }

    fn deliver(self: *Server, context: *Context, queued: mq.Envelope) void {
        const previous = current_handle;
        current_handle = context.mailbox.handle;
        defer current_handle = previous;

        const message = queued.message;
        switch (context.handler) {
            .zig => |handler| handler.callback(self, context.mailbox.handle, handler.userdata, message),
            .c => |handler| if (handler.callback) |callback| {
                const data: ?*const anyopaque = switch (queued.storage) {
                    .libc => message.payload.ptr,
                    .absent => null,
                    .zig => unreachable,
                };
                if (callback(@ptrCast(context), handler.userdata, message.protocol, message.session, message.source, data, message.payload.len) != 0) return;
            },
        }
        self.freePayload(queued);
    }

    fn freePayload(self: *Server, queued: mq.Envelope) void {
        switch (queued.storage) {
            .zig => self.allocator.free(queued.message.payload),
            .libc => std.c.free(@constCast(queued.message.payload.ptr)),
            .absent => {},
        }
    }

    fn destroyContext(self: *Server, context: *Context) void {
        while (context.mailbox.pop()) |queued| self.freePayload(queued);
        context.mailbox.deinit();
        if (context.handler == .c) {
            const handler = context.handler.c;
            if (handler.release) |release| release(handler.instance);
        }
        self.allocator.destroy(context);
    }
};

fn copyCPayload(bytes: []const u8) Allocator.Error![]const u8 {
    const allocation = std.c.malloc(bytes.len + 1) orelse return error.OutOfMemory;
    const copy: [*]u8 = @ptrCast(allocation);
    @memcpy(copy[0..bytes.len], bytes);
    copy[bytes.len] = 0;
    return copy[0..bytes.len];
}

fn fromC(context: *CContext) *Server.Context {
    return @ptrCast(@alignCast(context));
}

export fn skynet_callback(context: *CContext, userdata: ?*anyopaque, callback: ?CCallback) void {
    const handler = &fromC(context).handler.c;
    handler.callback = callback;
    handler.userdata = userdata;
}

export fn skynet_current_handle() u32 {
    return current_handle;
}

export fn skynet_command(context: *CContext, command: [*:0]const u8, parameter: ?[*:0]const u8) ?[*:0]const u8 {
    const service = fromC(context);
    const name = std.mem.span(command);
    if (std.mem.eql(u8, name, "REG")) {
        if (parameter) |value| if (value[0] != 0) return null;
        const result = std.fmt.bufPrintSentinel(&service.handler.c.result, ":{x}", .{service.mailbox.handle}, 0) catch unreachable;
        return result.ptr;
    }
    if (std.mem.eql(u8, name, "EXIT")) _ = service.server.retire(service.mailbox.handle);
    return null;
}

export fn skynet_send(
    context: ?*CContext,
    source: u32,
    destination: u32,
    message_type: c_int,
    supplied_session: c_int,
    data: ?*anyopaque,
    size: usize,
) c_int {
    const dontcopy = message_type & tag_dontcopy != 0;
    var owned = if (dontcopy) data else null;
    defer if (owned) |allocation| std.c.free(allocation);

    if (size > max_c_payload) return -2;
    if (data == null and size != 0) return -1;

    var session = supplied_session;
    const sender = if (context) |c_context| fromC(c_context) else null;
    if (message_type & tag_allocsession != 0) {
        const handler = &(sender orelse return -1).handler.c;
        if (session != 0) return -1;
        handler.session = if (handler.session == std.math.maxInt(c_int)) 1 else handler.session + 1;
        session = handler.session;
    }
    const from = if (source != 0) source else (sender orelse return -1).mailbox.handle;
    if (destination == 0) return if (data == null) session else -1;
    const server = if (sender) |service| service.server else active_server orelse return -1;
    const target = server.handles.lookup(destination) orelse return -1;

    var queued: mq.Envelope = .{
        .message = .{ .source = from, .session = session, .protocol = @truncate(@as(c_uint, @bitCast(message_type))), .payload = "" },
        .storage = .absent,
    };
    if (data) |pointer| {
        const bytes = @as([*]u8, @ptrCast(pointer))[0..size];
        queued.message.payload = if (dontcopy) bytes else copyCPayload(bytes) catch return -1;
        owned = @ptrCast(@constCast(queued.message.payload.ptr));
        queued.storage = .libc;
    }
    server.ready.send(&target.mailbox, queued) catch return -1;
    owned = null;
    return session;
}

test "two services exchange messages in mailbox order and each gets a turn" {
    const Exchange = struct {
        const Delivery = struct {
            target: u32,
            source: u32,
            session: i32,
            protocol: u8,
            byte: u8,
        };

        deliveries: [4]Delivery = undefined,
        count: usize = 0,
        reply_error: ?Server.SendError = null,

        fn receive(server: *Server, target: u32, userdata: ?*anyopaque, message: Message) void {
            const exchange: *@This() = @ptrCast(@alignCast(userdata.?));
            exchange.deliveries[exchange.count] = .{
                .target = target,
                .source = message.source,
                .session = message.session,
                .protocol = message.protocol,
                .byte = message.payload[0],
            };
            exchange.count += 1;
            if (message.protocol == 1) {
                server.send(message.source, .{
                    .source = target,
                    .session = message.session,
                    .protocol = 2,
                    .payload = message.payload,
                }) catch |err| {
                    exchange.reply_error = err;
                };
            }
        }
    };

    var exchange: Exchange = .{};
    var server = Server.init(std.testing.allocator, 0);
    defer server.deinit();
    const caller = try server.spawn(Exchange.receive, &exchange);
    const responder = try server.spawn(Exchange.receive, &exchange);

    var payload = [1]u8{'a'};
    try server.send(responder, .{ .source = caller, .session = 10, .protocol = 1, .payload = &payload });
    payload[0] = 'b';
    try server.send(responder, .{ .source = caller, .session = 11, .protocol = 1, .payload = &payload });
    payload[0] = 'c';

    while (server.dispatchOne()) {}
    try std.testing.expectEqual(null, exchange.reply_error);
    try std.testing.expectEqual(4, exchange.count);
    try std.testing.expectEqualSlices(Exchange.Delivery, &.{
        .{ .target = responder, .source = caller, .session = 10, .protocol = 1, .byte = 'a' },
        .{ .target = caller, .source = responder, .session = 10, .protocol = 2, .byte = 'a' },
        .{ .target = responder, .source = caller, .session = 11, .protocol = 1, .byte = 'b' },
        .{ .target = caller, .source = responder, .session = 11, .protocol = 2, .byte = 'b' },
    }, exchange.deliveries[0..exchange.count]);
}

fn countMessages(_: *Server, _: u32, userdata: ?*anyopaque, _: Message) void {
    const count: *usize = @ptrCast(@alignCast(userdata.?));
    count.* += 1;
}

test "delivery frees the payload and retirement drops queued messages" {
    var count: usize = 0;
    var survivor_count: usize = 0;
    var tracker = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var server = Server.init(tracker.allocator(), 0);
    defer server.deinit();
    const service = try server.spawn(countMessages, &count);
    const survivor = try server.spawn(countMessages, &survivor_count);

    const message: Message = .{ .source = 0, .session = 0, .protocol = 0, .payload = "payload" };
    const allocated_before_send = tracker.allocated_bytes;
    const freed_before_send = tracker.freed_bytes;
    try server.send(service, message);
    try std.testing.expectEqual(allocated_before_send + message.payload.len, tracker.allocated_bytes);
    try std.testing.expectEqual(freed_before_send, tracker.freed_bytes);
    try std.testing.expect(server.dispatchOne());
    try std.testing.expectEqual(freed_before_send + message.payload.len, tracker.freed_bytes);
    try std.testing.expectEqual(1, count);
    try std.testing.expect(!server.dispatchOne());

    try server.send(service, message);
    try server.send(service, message);
    try std.testing.expect(server.retire(service));
    try std.testing.expect(!server.retire(service));
    const allocated_after_retire = tracker.allocated_bytes;
    try std.testing.expectError(error.UnknownHandle, server.send(service, message));
    try std.testing.expectEqual(allocated_after_retire, tracker.allocated_bytes);
    try server.send(survivor, message);
    try std.testing.expect(server.dispatchOne());
    try std.testing.expect(!server.dispatchOne());
    try std.testing.expectEqual(1, count);
    try std.testing.expectEqual(1, survivor_count);
}

test "self retirement keeps the running message valid and drops the next one" {
    const Stop = struct {
        count: usize = 0,
        retired: bool = false,
        received: u8 = 0,
        send_error: ?Server.SendError = null,

        fn receive(server: *Server, service: u32, userdata: ?*anyopaque, message: Message) void {
            const state: *@This() = @ptrCast(@alignCast(userdata.?));
            state.count += 1;
            state.retired = server.retire(service);
            state.received = message.payload[0];
            server.send(service, message) catch |err| {
                state.send_error = err;
            };
        }
    };

    var state: Stop = .{};
    var server = Server.init(std.testing.allocator, 0);
    defer server.deinit();
    const service = try server.spawn(Stop.receive, &state);
    try server.send(service, .{ .source = 0, .session = 1, .protocol = 0, .payload = "first" });
    try server.send(service, .{ .source = 0, .session = 2, .protocol = 0, .payload = "second" });

    try std.testing.expect(server.dispatchOne());
    try std.testing.expect(!server.dispatchOne());
    try std.testing.expectEqual(1, state.count);
    try std.testing.expect(state.retired);
    try std.testing.expectEqual(@as(u8, 'f'), state.received);
    try std.testing.expectEqual(error.UnknownHandle, state.send_error.?);
}

test "server teardown frees idle, queued and retired services without dispatch" {
    var count: usize = 0;
    {
        var server = Server.init(std.testing.allocator, 0);
        defer server.deinit();
        const retired = try server.spawn(countMessages, &count);
        const queued = try server.spawn(countMessages, &count);
        _ = try server.spawn(countMessages, &count);
        try std.testing.expect(!server.dispatchOne());
        try std.testing.expect(server.retire(retired));
        try server.send(queued, .{ .source = 0, .session = 0, .protocol = 0, .payload = "pending" });
    }
    try std.testing.expectEqual(0, count);
}

test "allocation failures clean up partially created services and messages" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: Allocator) !void {
            const burst = 128;
            var count: usize = 0;
            var server = Server.init(allocator, 0);
            defer server.deinit();
            const service = try server.spawn(countMessages, &count);
            for (0..burst) |_| {
                try server.send(service, .{ .source = 0, .session = 0, .protocol = 0, .payload = "burst" });
            }
            while (server.dispatchOne()) {}
            try std.testing.expectEqual(burst, count);
        }
    }.run, .{});
}
