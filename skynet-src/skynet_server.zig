//! Single-threaded service registration, message dispatch and retirement.
const std = @import("std");
const handle = @import("skynet_handle.zig");
const mq = @import("skynet_mq.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const Message = mq.Message;

pub const Server = struct {
    /// The callback borrows the message and its payload until it returns.
    /// It may spawn, send or retire services, including itself.
    /// Call `dispatchOne` and `deinit` only outside a running callback.
    pub const Callback = *const fn (*Server, u32, ?*anyopaque, Message) void;
    pub const SendError = Allocator.Error || error{UnknownHandle};

    const Context = struct {
        mailbox: mq.Mailbox,
        callback: Callback,
        userdata: ?*anyopaque,
        retired: bool = false,
    };
    const Handles = handle.Table(Context);

    allocator: Allocator,
    handles: Handles,
    ready: mq.ReadyQueue = .{},
    dispatching: bool = false,

    pub fn init(allocator: Allocator, harbor: u8) Server {
        return .{ .allocator = allocator, .handles = Handles.init(allocator, harbor) };
    }

    /// Drop outstanding messages and destroy all services without invoking callbacks.
    /// Call only when no callback is running.
    pub fn deinit(self: *Server) void {
        assert(!self.dispatching);
        var contexts = self.handles.valueIterator();
        while (contexts.next()) |entry| self.ready.scheduleIfIdle(&entry.*.mailbox);
        self.handles.deinit();
        while (self.ready.take()) |mailbox| {
            self.destroyContext(@fieldParentPtr("mailbox", mailbox));
        }
    }

    /// Keep userdata alive until retirement and the end of any running callback.
    pub fn spawn(self: *Server, callback: Callback, userdata: ?*anyopaque) (Allocator.Error || error{HandleExhausted})!u32 {
        const context = try self.allocator.create(Context);
        errdefer self.allocator.destroy(context);
        const service = try self.handles.register(context);
        errdefer _ = self.handles.retire(service);
        context.* = .{
            .mailbox = try mq.Mailbox.init(self.allocator, service),
            .callback = callback,
            .userdata = userdata,
        };
        self.ready.activate(&context.mailbox);
        return service;
    }

    /// The caller keeps its payload. On success the mailbox owns a copy.
    pub fn send(self: *Server, destination: u32, message: Message) SendError!void {
        const context = self.handles.lookup(destination) orelse return error.UnknownHandle;
        var queued = message;
        queued.payload = try self.allocator.dupe(u8, message.payload);
        errdefer self.allocator.free(queued.payload);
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

        while (self.ready.take()) |mailbox| {
            const context: *Context = @fieldParentPtr("mailbox", mailbox);
            if (context.retired) {
                self.destroyContext(context);
                continue;
            }

            const message = mailbox.pop() orelse continue;
            context.callback(self, mailbox.handle, context.userdata, message);
            self.allocator.free(message.payload);
            if (context.retired) {
                self.destroyContext(context);
            } else {
                self.ready.requeue(mailbox);
            }
            return true;
        }
        return false;
    }

    fn destroyContext(self: *Server, context: *Context) void {
        while (context.mailbox.pop()) |message| self.allocator.free(message.payload);
        context.mailbox.deinit();
        self.allocator.destroy(context);
    }
};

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
