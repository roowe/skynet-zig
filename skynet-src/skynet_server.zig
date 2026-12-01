//! Service registration, mailbox handoff and retirement for multiple workers.
const builtin = @import("builtin");
const std = @import("std");
const Environment = @import("skynet_env.zig").Environment;
const modules_api = @import("skynet_module.zig");
const handle = @import("skynet_handle.zig");
const mq = @import("skynet_mq.zig");
const net = @import("socket_server.zig");
const socket_message = @import("skynet_socket.zig");
const timer = @import("skynet_timer.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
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
    /// A callback owns its service's dispatch turn until it returns.
    pub const Callback = *const fn (*Server, u32, ?*anyopaque, Message) void;
    pub const SendError = Allocator.Error || error{ UnknownHandle, ServerStopped };
    pub const SocketError = net.Error || error{ UnknownHandle, ServerStopped, NetworkUnavailable };
    const SpawnError = Allocator.Error || error{ HandleExhausted, ServerStopped };

    const Context = struct {
        server: *Server,
        mailbox: mq.Mailbox,
        handler: Handler,
        timeouts: timer.Wheel.Target = .{},
        bootstrap: bool = false,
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
            name_result: ?*handle.NameBinding = null,
            timeout_result: [11]u8 = undefined,
        },
    };
    const Handles = handle.Table(Context);
    const WaitProbe = if (builtin.is_test) struct {
        parked: usize = 0,
        changed: Io.Condition = .init,
    } else void;

    allocator: Allocator,
    io: Io,
    environment: Environment = .{},
    modules: ?*modules_api.Registry = null,
    clock: timer.Clock,
    // The scheduler lock covers the timer wheel, handle table, mailboxes and socket state.
    mutex: Io.Mutex = .init,
    work_available: Io.Condition = .init,
    idle: Io.Condition = .init,
    handles: Handles,
    timers: timer.Wheel,
    sockets: ?net.SocketServer = null,
    socket_failure: ?net.Error = null,
    ready: mq.ReadyQueue = .{},
    in_flight: usize = 0,
    stopping: bool = false,
    bootstrap_failed: bool = false,
    wait_probe: WaitProbe = if (builtin.is_test) .{} else {},

    pub fn init(allocator: Allocator, io: Io, harbor: u8) Server {
        return initWithClock(allocator, io, harbor, .{});
    }

    pub fn initWithClock(allocator: Allocator, io: Io, harbor: u8, source: timer.Clock.Source) Server {
        return .{
            .allocator = allocator,
            .io = io,
            .clock = timer.Clock.init(io, source),
            .handles = Handles.init(allocator, harbor),
            .timers = timer.Wheel.init(allocator),
        };
    }

    /// Install the reactor before starting workers or creating services.
    pub fn enableNetwork(self: *Server) net.Error!void {
        assert(self.sockets == null);
        self.sockets = try net.SocketServer.init(self.allocator);
    }

    /// Drop outstanding messages and release all services without dispatching messages.
    /// Call after workers and any other callers have stopped using the server.
    pub fn deinit(self: *Server) void {
        assert(active_server != self);
        const previous = active_server;
        active_server = self;
        defer active_server = previous;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        assert(self.in_flight == 0);
        self.stopLocked();
        defer self.environment.deinit(self.allocator);
        defer if (self.sockets) |*sockets| sockets.deinit();

        var contexts = self.handles.valueIterator();
        while (contexts.next()) |entry| _ = self.ready.scheduleIfIdle(&entry.*.mailbox);
        self.handles.clearRetainingCapacity();
        defer self.handles.deinit();
        while (self.ready.take()) |mailbox| {
            self.destroyContextLocked(@fieldParentPtr("mailbox", mailbox));
        }
        assert(self.timers.isEmpty());
    }

    /// Keep userdata alive until retirement and the end of any running callback.
    pub fn spawn(self: *Server, callback: Callback, userdata: ?*anyopaque) SpawnError!u32 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const context = try self.createContextLocked(.{ .zig = .{ .callback = callback, .userdata = userdata } });
        self.ready.activate(&context.mailbox);
        self.work_available.signal(self.io);
        return context.mailbox.handle;
    }

    pub fn launchModule(self: *Server, module: modules_api.Module, args: ?[*:0]const u8, bootstrap: bool) !u32 {
        const instance = try module.createInstance();
        return self.initC(.{ .c = .{ .instance = instance, .release = module.release } }, module.initialize, args, bootstrap);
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
        return self.initC(.{ .c = .{ .instance = instance, .release = release } }, initialize, parameter, false);
    }

    fn initC(self: *Server, handler: Handler, initialize: CInit, parameter: ?[*:0]const u8, bootstrap: bool) (SpawnError || error{ModuleInitFailed})!u32 {
        const previous = active_server;
        active_server = self;
        defer active_server = previous;

        self.mutex.lockUncancelable(self.io);
        const context = self.createContextLocked(handler) catch |err| {
            self.mutex.unlock(self.io);
            if (handler.c.release) |release_instance| release_instance(handler.c.instance);
            return err;
        };
        context.bootstrap = bootstrap;
        const service = context.mailbox.handle;
        self.in_flight += 1;
        self.mutex.unlock(self.io);

        const result = initialize(handler.c.instance, @ptrCast(context), parameter);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (result != 0) _ = self.retireLocked(service);
        self.ready.activate(&context.mailbox);
        self.work_available.signal(self.io);
        self.completeLocked();
        if (result != 0) return error.ModuleInitFailed;
        return service;
    }

    fn createContextLocked(self: *Server, handler: Handler) SpawnError!*Context {
        if (self.stopping) return error.ServerStopped;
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
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) return error.ServerStopped;
        const context = self.handles.lookup(destination) orelse return error.UnknownHandle;
        var queued: mq.Envelope = .{ .message = message };
        if (context.handler == .c) {
            queued.storage = .libc;
            queued.message.payload = try copyCPayload(message.payload);
        } else {
            queued.message.payload = try self.allocator.dupe(u8, message.payload);
        }
        errdefer self.freePayload(queued);
        try self.enqueueLocked(context, queued);
    }

    /// Schedule an empty response. Delays are in centiseconds. Nonpositive
    /// delays enqueue immediately, and retirement cancels pending entries.
    pub fn scheduleTimeout(self: *Server, destination: u32, delay: i32, session: i32) SendError!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) return error.ServerStopped;
        const context = self.handles.lookup(destination) orelse return error.UnknownHandle;
        try self.timeoutLocked(context, delay, session);
    }

    fn timeoutLocked(self: *Server, context: *Context, delay: i32, session: i32) Allocator.Error!void {
        if (delay <= 0) return self.enqueueTimeoutLocked(context, session);

        const elapsed = self.clock.elapsed(self.io);
        const tick = elapsed / timer.tick_ns;
        try self.advanceTimersLocked(tick);
        // Round a fractional tick up so the full requested duration elapses.
        const partial_tick: u64 = @intFromBool(elapsed % timer.tick_ns != 0);
        const deadline = tick + partial_tick + @as(u32, @intCast(delay));
        const wake_supervisor = self.timers.isEmpty();
        try self.timers.schedule(&context.timeouts, deadline, session);
        if (wake_supervisor) self.idle.signal(self.io);
    }

    /// Sample an injected clock without waiting on real time.
    pub fn advanceTimers(self: *Server) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.stopping) try self.advanceTimersLocked(self.clock.elapsed(self.io) / timer.tick_ns);
    }

    fn advanceTimersLocked(self: *Server, tick: u64) Allocator.Error!void {
        while (self.timers.firstDue(tick)) |entry| {
            const context: *Context = @fieldParentPtr("timeouts", entry.target);
            try self.enqueueTimeoutLocked(context, entry.session);
            self.timers.remove(entry);
        }
    }

    fn enqueueTimeoutLocked(self: *Server, context: *Context, session: i32) Allocator.Error!void {
        try self.enqueueLocked(context, .{
            .message = .{ .source = 0, .session = session, .protocol = 1, .payload = "" },
            .storage = .absent,
        });
    }

    /// Invalidate the handle immediately. The dispatcher reclaims the mailbox
    /// once it owns it and any running callback has returned.
    pub fn retire(self: *Server, service: u32) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.retireLocked(service);
    }

    fn retireLocked(self: *Server, service: u32) bool {
        const context = self.handles.retire(service) orelse return false;
        context.retired = true;
        self.timers.cancel(&context.timeouts);
        if (self.sockets) |*sockets| sockets.retire(service);
        if (self.ready.scheduleIfIdle(&context.mailbox)) self.work_available.signal(self.io);
        return true;
    }

    /// Deliver one ready message, including when no worker pool is running.
    /// Call from outside this server's service entry points.
    pub fn dispatchOne(self: *Server) bool {
        assert(active_server != self);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.dispatchLocked();
    }

    /// Wait when no mailbox is ready. Returns after a stop request.
    pub fn runWorker(self: *Server) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.stopping) {
            if (self.dispatchLocked() or self.stopping) continue;
            if (builtin.is_test) {
                self.wait_probe.parked += 1;
                self.wait_probe.changed.signal(self.io);
            }
            self.work_available.waitUncancelable(self.io, &self.mutex);
            if (builtin.is_test) self.wait_probe.parked -= 1;
        }
    }

    /// Blocking kernel waits run outside the scheduler lock.
    pub fn runSockets(self: *Server) void {
        const poller = self.sockets.?.poller;
        while (true) {
            const readiness = poller.wait(-1);
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.stopping) return;
            const ready = (readiness catch |err| {
                self.failSocketsLocked(err);
                return;
            }).?;
            self.sockets.?.tick = self.clock.elapsed(self.io) / timer.tick_ns;
            const event = self.sockets.?.handle(ready) catch |err| {
                self.failSocketsLocked(err);
                return;
            };
            if (event) |message| {
                self.forwardSocketEventLocked(message) catch |err| {
                    self.failSocketsLocked(err);
                    return;
                };
            }
        }
    }

    pub fn listenSocket(self: *Server, owner: *CContext, address: net.Address, backlog: u31) SocketError!i32 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const sockets = try self.socketServerLocked(owner);
        const event = try sockets.listen(contextHandle(owner), address, backlog);
        errdefer _ = sockets.close(event.id, true) catch unreachable;
        try self.forwardSocketEventLocked(event);
        return event.id;
    }

    pub fn connectSocket(self: *Server, owner: *CContext, address: net.Address) SocketError!i32 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const sockets = try self.socketServerLocked(owner);
        return sockets.connect(contextHandle(owner), address);
    }

    pub fn bindSocket(self: *Server, owner: *CContext, fd: c_int) SocketError!i32 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const sockets = try self.socketServerLocked(owner);
        const event = try sockets.bindFd(contextHandle(owner), fd);
        errdefer if (event.kind == .binding) {
            _ = sockets.close(event.id, true) catch unreachable;
        };
        try self.forwardSocketEventLocked(event);
        return event.id;
    }

    pub fn sendSocket(self: *Server, owner: *CContext, id: i32, bytes: []const u8, low_priority: bool) SocketError!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const sockets = try self.socketServerLocked(owner);
        if (!sockets.owns(fromC(owner).mailbox.handle, id)) return error.UnknownSocket;
        try sockets.send(id, bytes, low_priority);
    }

    pub fn startSocket(self: *Server, owner: *CContext, id: i32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const sockets = self.socketServerLocked(owner) catch return;
        const event = sockets.start(contextHandle(owner), id) catch |err| switch (err) {
            error.UnknownSocket, error.InvalidState => net.Event{ .id = id, .owner = contextHandle(owner), .kind = .{ .failed = .BADF } },
            else => return self.failSocketsLocked(err),
        };
        if (event) |message| self.forwardSocketEventLocked(message) catch |err| self.failSocketsLocked(err);
    }

    pub fn pauseSocket(self: *Server, owner: *CContext, id: i32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const sockets = self.socketServerLocked(owner) catch return;
        if (sockets.owns(contextHandle(owner), id))
            sockets.pause(id) catch |err| self.failSocketsLocked(err);
    }

    pub fn nodelaySocket(self: *Server, owner: *CContext, id: i32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const sockets = self.socketServerLocked(owner) catch return;
        if (sockets.owns(contextHandle(owner), id)) sockets.nodelay(id);
    }

    pub fn closeSocket(self: *Server, owner: *CContext, id: i32, shutdown: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const sockets = self.socketServerLocked(owner) catch return;
        if (!sockets.owns(fromC(owner).mailbox.handle, id)) return;
        const event = sockets.close(id, shutdown) catch |err| {
            self.failSocketsLocked(err);
            return;
        };
        if (event) |message| self.forwardSocketEventLocked(message) catch |err| self.failSocketsLocked(err);
    }

    fn socketServerLocked(self: *Server, owner: *CContext) SocketError!*net.SocketServer {
        if (self.stopping) return error.ServerStopped;
        const context = fromC(owner);
        if (self.handles.lookup(context.mailbox.handle) != context) return error.UnknownHandle;
        return if (self.sockets) |*sockets| sockets else error.NetworkUnavailable;
    }

    fn forwardSocketEventLocked(self: *Server, event: net.Event) Allocator.Error!void {
        defer event.deinit(self.allocator);
        const context = self.handles.lookup(event.owner).?;
        const queued = try socket_message.encode(event);
        errdefer self.freePayload(queued);
        try self.enqueueLocked(context, queued);
    }

    fn failSocketsLocked(self: *Server, failure: net.Error) void {
        self.socket_failure = failure;
        self.stopLocked();
    }

    /// Stop idle workers immediately. In-flight turns finish before joining.
    pub fn stop(self: *Server) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.stopLocked();
    }

    /// Drive the clock until timers, sockets, and scheduler work have drained.
    /// Call from outside this server's service entry points.
    pub fn stopWhenIdle(self: *Server) (net.Error || Io.Cancelable || error{ModuleInitFailed})!void {
        assert(active_server != self);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.stopping) {
            const tick = self.clock.elapsed(self.io) / timer.tick_ns;
            self.advanceTimersLocked(tick) catch {
                // The due entry stays queued. Give workers time to make mailbox space.
            };
            if (self.timers.isEmpty()) {
                if (self.isIdleLocked()) break;
                self.idle.waitUncancelable(self.io, &self.mutex);
            } else {
                const deadline = self.clock.timestamp(tick + 1);
                self.idle.waitTimeout(self.io, &self.mutex, .{ .deadline = deadline }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => return error.Canceled,
                };
            }
        }
        self.stopLocked();
        if (self.socket_failure) |failure| return failure;
        if (self.bootstrap_failed) return error.ModuleInitFailed;
    }

    fn stopLocked(self: *Server) void {
        if (self.stopping) return;
        self.stopping = true;
        if (self.sockets) |*sockets| sockets.wake();
        self.work_available.broadcast(self.io);
        self.idle.broadcast(self.io);
    }

    fn isIdleLocked(self: *Server) bool {
        if (self.sockets) |*sockets| if (!sockets.isEmpty()) return false;
        return self.in_flight == 0 and self.ready.isEmpty();
    }

    fn completeLocked(self: *Server) void {
        self.in_flight -= 1;
        if (self.isIdleLocked()) self.idle.broadcast(self.io);
    }

    fn enqueueLocked(self: *Server, context: *Context, queued: mq.Envelope) Allocator.Error!void {
        if (try self.ready.send(&context.mailbox, queued)) self.work_available.signal(self.io);
    }

    /// The caller holds the scheduler lock on entry and on return.
    fn dispatchLocked(self: *Server) bool {
        const previous = active_server;
        active_server = self;
        defer active_server = previous;

        while (!self.stopping) {
            const mailbox = self.ready.take() orelse {
                if (self.isIdleLocked()) self.idle.broadcast(self.io);
                return false;
            };
            const context: *Context = @fieldParentPtr("mailbox", mailbox);
            if (context.retired) {
                self.in_flight += 1;
                self.destroyContextLocked(context);
                self.completeLocked();
                continue;
            }

            var queued = mailbox.pop() orelse continue;
            const handler = context.handler;
            self.in_flight += 1;
            // A dispatching mailbox cannot be queued or destroyed by another worker.
            self.mutex.unlock(self.io);
            const retained = self.deliver(context, handler, &queued);
            self.mutex.lockUncancelable(self.io);
            if (!retained) self.freePayload(queued);
            if (context.retired) {
                self.destroyContextLocked(context);
            } else if (self.ready.finishTurn(mailbox)) {
                self.work_available.signal(self.io);
            }
            self.completeLocked();
            return true;
        }
        return false;
    }

    fn deliver(self: *Server, context: *Context, handler: Handler, queued: *mq.Envelope) bool {
        const previous = current_handle;
        current_handle = context.mailbox.handle;
        defer current_handle = previous;

        const message = queued.message;
        switch (handler) {
            .zig => |zig| zig.callback(self, context.mailbox.handle, zig.userdata, message),
            .c => |c| if (c.callback) |callback| {
                const data: ?*const anyopaque = switch (queued.storage) {
                    .libc => message.payload.ptr,
                    .absent => null,
                    .zig => unreachable,
                };
                queued.socket_buffer = null;
                return callback(@ptrCast(context), c.userdata, message.protocol, message.session, message.source, data, message.payload.len) != 0;
            },
        }
        return false;
    }

    fn freePayload(self: *Server, queued: mq.Envelope) void {
        if (queued.socket_buffer) |buffer| std.c.free(buffer);
        switch (queued.storage) {
            .zig => self.allocator.free(queued.message.payload),
            .libc => std.c.free(@constCast(queued.message.payload.ptr)),
            .absent => {},
        }
    }

    fn destroyContextLocked(self: *Server, context: *Context) void {
        self.timers.cancel(&context.timeouts);
        while (context.mailbox.pop()) |queued| self.freePayload(queued);
        context.mailbox.deinit();
        if (context.handler == .c) {
            const handler = context.handler.c;
            if (handler.release) |release| {
                self.mutex.unlock(self.io);
                release(handler.instance);
                self.mutex.lockUncancelable(self.io);
            }
            if (context.handler.c.name_result) |result| self.handles.releaseName(result);
        }
        self.allocator.destroy(context);
    }

    pub fn awaitParkedWorkersForTest(self: *Server, count: usize, timeout: Io.Timeout) !void {
        comptime assert(builtin.is_test);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const deadline = timeout.toDeadline(self.io);
        while (self.wait_probe.parked != count) {
            try self.wait_probe.changed.waitTimeout(self.io, &self.mutex, deadline);
        }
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

pub fn socketService(context: *CContext) *Server {
    return fromC(context).server;
}

export fn skynet_socket_info() ?*@import("socket_info.zig").Info {
    const server = active_server orelse return null;
    server.mutex.lockUncancelable(server.io);
    defer server.mutex.unlock(server.io);
    const sockets = if (server.sockets) |*value| value else return null;
    return sockets.snapshot() catch null;
}

pub fn contextHandle(context: *CContext) u32 {
    return fromC(context).mailbox.handle;
}

pub fn failLaunch(context: *CContext) void {
    const service = fromC(context);
    const server = service.server;
    {
        server.mutex.lockUncancelable(server.io);
        defer server.mutex.unlock(server.io);
        if (!service.retired) _ = server.retireLocked(service.mailbox.handle);
        if (service.bootstrap) {
            server.bootstrap_failed = true;
            server.stopLocked();
            return;
        }
    }
    _ = skynet_sendname(context, 0, ".launcher", 0, 0, @constCast("ERROR".ptr), 5);
}

pub export fn skynet_callback(context: *CContext, userdata: ?*anyopaque, callback: ?CCallback) void {
    const service = fromC(context);
    const server = service.server;
    server.mutex.lockUncancelable(server.io);
    defer server.mutex.unlock(server.io);
    const handler = &service.handler.c;
    handler.callback = callback;
    handler.userdata = userdata;
}

export fn skynet_current_handle() u32 {
    return current_handle;
}

export fn skynet_now() u64 {
    const server = active_server orelse return 0;
    return server.clock.now(server.io);
}

pub export fn skynet_command(context: *CContext, command: [*:0]const u8, parameter: ?[*:0]const u8) ?[*:0]const u8 {
    const service = fromC(context);
    const name = std.mem.span(command);
    if (std.mem.eql(u8, name, "REG")) {
        if (parameter) |value| if (value[0] != 0) return bindName(service, std.mem.span(value), service.mailbox.handle);
        return (std.fmt.bufPrintSentinel(&service.handler.c.result, ":{x}", .{service.mailbox.handle}, 0) catch unreachable).ptr;
    }
    if (std.mem.eql(u8, name, "NAME")) {
        var tokens = std.mem.tokenizeAny(u8, std.mem.span(parameter orelse return null), &std.ascii.whitespace);
        const local_name = tokens.next() orelse return null;
        const id = parseAddress(tokens.next() orelse return null) orelse return null;
        return bindName(service, local_name, id);
    }
    if (std.mem.eql(u8, name, "QUERY")) {
        const local_name = parameter orelse return null;
        if (local_name[0] != '.') return null;
        const id = skynet_queryname(context, local_name);
        if (id == 0) return null;
        return (std.fmt.bufPrintSentinel(&service.handler.c.result, ":{x}", .{id}, 0) catch unreachable).ptr;
    }
    if (std.mem.eql(u8, name, "LAUNCH")) {
        const registry = service.server.modules orelse return null;
        const input = std.mem.span(parameter orelse return null);
        const end = std.mem.indexOfAny(u8, input, " \t\r\n") orelse input.len;
        if (end == 0) return null;
        const module = registry.get(input[0..end], null) catch return null;
        const args = if (end < input.len) blk: {
            var lines = std.mem.splitAny(u8, input[end + 1 ..], "\r\n");
            break :blk service.server.allocator.dupeSentinel(u8, lines.first(), 0) catch return null;
        } else null;
        defer if (args) |owned| service.server.allocator.free(owned);
        const id = service.server.launchModule(module, if (args) |a| a.ptr else null, false) catch return null;
        return (std.fmt.bufPrintSentinel(&service.handler.c.result, ":{X:0>8}", .{id}, 0) catch unreachable).ptr;
    }
    if (std.mem.eql(u8, name, "TIMEOUT")) {
        const value = parameter orelse return null;
        const delay = std.fmt.parseInt(i32, std.mem.span(value), 10) catch return null;
        const server = service.server;
        server.mutex.lockUncancelable(server.io);
        defer server.mutex.unlock(server.io);
        if (server.stopping or service.retired) return null;
        const session = nextSessionLocked(service);
        server.timeoutLocked(service, delay, session) catch return null;
        const result = std.fmt.bufPrintSentinel(&service.handler.c.timeout_result, "{d}", .{session}, 0) catch unreachable;
        return result.ptr;
    }
    if (std.mem.eql(u8, name, "GETENV")) {
        const key = std.mem.span(parameter orelse return null);
        const server = service.server;
        server.mutex.lockUncancelable(server.io);
        defer server.mutex.unlock(server.io);
        return if (server.environment.get(key)) |value| value.ptr else null;
    }
    if (std.mem.eql(u8, name, "SETENV")) {
        const pair = std.mem.span(parameter orelse return null);
        const separator = std.mem.indexOfScalar(u8, pair, ' ') orelse return null;
        if (separator == 0) return null;
        const server = service.server;
        server.mutex.lockUncancelable(server.io);
        defer server.mutex.unlock(server.io);
        _ = server.environment.set(server.allocator, pair[0..separator], pair[separator + 1 ..]) catch return null;
        return null;
    }
    if (std.mem.eql(u8, name, "EXIT")) _ = service.server.retire(service.mailbox.handle);
    return null;
}

fn nextSessionLocked(context: *Server.Context) c_int {
    const handler = &context.handler.c;
    handler.session = if (handler.session == std.math.maxInt(c_int)) 1 else handler.session + 1;
    return handler.session;
}

fn parseAddress(address: []const u8) ?u32 {
    if (address.len < 2 or address[0] != ':') return null;
    return std.fmt.parseUnsigned(u32, address[1..], 16) catch null;
}

fn bindName(service: *Server.Context, name: []const u8, id: u32) ?[*:0]const u8 {
    if (name.len < 2 or name[0] != '.') return null;
    const server = service.server;
    server.mutex.lockUncancelable(server.io);
    defer server.mutex.unlock(server.io);
    // NAME may bind another service, which can retire before the caller reads the result.
    if (service.retired) return null;
    const result = (server.handles.bind(name[1..], id) catch return null) orelse return null;
    if (service.handler.c.name_result) |previous| server.handles.releaseName(previous);
    service.handler.c.name_result = result;
    return result.text.ptr;
}

export fn skynet_queryname(context: ?*CContext, address: [*:0]const u8) u32 {
    if (address[0] != '.') return parseAddress(std.mem.span(address)) orelse 0;
    const server = if (context) |ctx| fromC(ctx).server else active_server orelse return 0;
    server.mutex.lockUncancelable(server.io);
    defer server.mutex.unlock(server.io);
    return server.handles.findName(std.mem.span(address)[1..]) orelse 0;
}

pub export fn skynet_send(
    context: ?*CContext,
    source: u32,
    destination: u32,
    message_type: c_int,
    supplied_session: c_int,
    data: ?*anyopaque,
    size: usize,
) c_int {
    return sendTo(context, source, .{ .id = destination }, message_type, supplied_session, data, size);
}

const Destination = union(enum) { id: u32, name: []const u8 };

fn sendTo(context: ?*CContext, source: u32, destination: Destination, message_type: c_int, supplied_session: c_int, data: ?*anyopaque, size: usize) c_int {
    const dontcopy = message_type & tag_dontcopy != 0;
    var owned = if (dontcopy) data else null;
    defer if (owned) |allocation| std.c.free(allocation);

    if (size > max_c_payload) return -2;
    if (data == null and size != 0) return -1;

    const sender = if (context) |c_context| fromC(c_context) else null;
    const from = if (source != 0) source else (sender orelse return -1).mailbox.handle;
    const allocsession = message_type & tag_allocsession != 0;
    if (destination == .id and destination.id == 0 and !allocsession) return if (data == null) supplied_session else -1;

    const server = if (sender) |service| service.server else active_server orelse return -1;
    server.mutex.lockUncancelable(server.io);
    defer server.mutex.unlock(server.io);
    if (server.stopping) return -1;

    const id = switch (destination) {
        .id => |address| address,
        .name => |local_name| server.handles.findName(local_name) orelse return -1,
    };
    var session = supplied_session;
    if (allocsession) {
        if (session != 0) return -1;
        session = nextSessionLocked(sender orelse return -1);
    }
    if (id == 0) return if (data == null) session else -1;
    const target = server.handles.lookup(id) orelse return -1;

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
    server.enqueueLocked(target, queued) catch return -1;
    owned = null;
    return session;
}

export fn skynet_sendname(
    context: ?*CContext,
    source: u32,
    address: [*:0]const u8,
    message_type: c_int,
    session: c_int,
    data: ?*anyopaque,
    size: usize,
) c_int {
    const text = std.mem.span(address);
    if (address[0] == '.') return sendTo(context, source, .{ .name = text[1..] }, message_type, session, data, size);
    const destination = parseAddress(text) orelse 0;
    if (destination == 0) {
        if (message_type & tag_dontcopy != 0) std.c.free(data);
        return -1;
    }
    return skynet_send(context, source, destination, message_type, session, data, size);
}

export fn skynet_isremote(context: *CContext, handle_id: u32, harbor: ?*c_int) c_int {
    const node = handle_id >> 24;
    if (harbor) |out| out.* = @intCast(node);
    return @intFromBool(node != 0 and node != contextHandle(context) >> 24);
}

test "local name command results outlive later bindings while their target is registered" {
    const Probe = struct {
        fn initialize(_: *anyopaque, _: *CContext, _: ?[*:0]const u8) callconv(.c) c_int {
            return 0;
        }
    };
    var tracker = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = tracker.allocator();
    var server = Server.init(allocator, std.testing.io, 0);
    defer server.deinit();
    var instance: u8 = 0;
    const caller = try server.spawnC(&instance, Probe.initialize, null, null);
    const target = try server.spawnC(&instance, Probe.initialize, null, null);
    const context: *CContext = @ptrCast(server.handles.lookup(caller).?);
    try server.handles.names.ensureTotalCapacity(allocator, 2);

    const first = skynet_command(context, "REG", ".caller") orelse return error.RegistrationFailed;
    const before = tracker.deallocations;
    var buffer: [32]u8 = undefined;
    const parameter = try std.fmt.bufPrintSentinel(&buffer, ".child :{x}", .{target}, 0);
    const latest = skynet_command(context, "NAME", parameter.ptr) orelse return error.RegistrationFailed;
    try std.testing.expectEqual(before, tracker.deallocations);
    try std.testing.expectEqualStrings("caller", std.mem.span(first));

    try std.testing.expect(server.retire(target));
    try std.testing.expectEqual(0, skynet_queryname(context, ".child"));
    try std.testing.expectEqualStrings("child", std.mem.span(latest));
}

const ManualClock = struct {
    nanoseconds: u64 = 0,
    sampled: ?*Io.Event = null,

    fn source(self: *const ManualClock) timer.Clock.Source {
        return .{ .context = self, .read = read };
    }

    fn read(io: Io, context: ?*const anyopaque) Io.Timestamp {
        const clock: *const ManualClock = @ptrCast(@alignCast(context.?));
        if (clock.sampled) |event| event.set(io);
        return .fromNanoseconds(clock.nanoseconds);
    }
};

const TimeoutProbe = struct {
    sessions: [8]i32 = undefined,
    count: usize = 0,
    response_valid: bool = true,

    fn receive(_: *Server, _: u32, userdata: ?*anyopaque, message: Message) void {
        const self: *TimeoutProbe = @ptrCast(@alignCast(userdata.?));
        if (message.protocol != 1) return;
        self.response_valid = self.response_valid and message.source == 0 and message.payload.len == 0;
        self.sessions[self.count] = message.session;
        self.count += 1;
    }
};

test "manual clock delivers immediate timeouts and respects full delayed duration exactly once" {
    var clock: ManualClock = .{};
    var probe: TimeoutProbe = .{};
    var server = Server.initWithClock(std.testing.allocator, std.testing.io, 0, clock.source());
    defer server.deinit();
    const service = try server.spawn(TimeoutProbe.receive, &probe);

    try server.scheduleTimeout(service, 0, 1);
    try server.scheduleTimeout(service, -2, 2);
    try std.testing.expect(server.dispatchOne());
    try std.testing.expect(server.dispatchOne());
    try std.testing.expect(!server.dispatchOne());
    try std.testing.expectEqual(2, probe.count);

    clock.nanoseconds = 3 * timer.tick_ns + timer.tick_ns / 2;
    try server.scheduleTimeout(service, 2, 3);
    clock.nanoseconds = 6 * timer.tick_ns - 1;
    try server.advanceTimers();
    try std.testing.expect(!server.dispatchOne());

    clock.nanoseconds += 1;
    try server.advanceTimers();
    try server.advanceTimers();
    try std.testing.expect(server.dispatchOne());
    clock.nanoseconds += 2 * timer.tick_ns;
    try server.advanceTimers();
    try std.testing.expect(!server.dispatchOne());
    try std.testing.expectEqualSlices(i32, &.{ 1, 2, 3 }, probe.sessions[0..probe.count]);
    try std.testing.expect(probe.response_valid);
}

test "retiring a timer target cancels only its entries even if its handle is reused" {
    var clock: ManualClock = .{};
    var retired: TimeoutProbe = .{};
    var survivor: TimeoutProbe = .{};
    var replacement: TimeoutProbe = .{};
    var server = Server.initWithClock(std.testing.allocator, std.testing.io, 0, clock.source());
    defer server.deinit();
    const old = try server.spawn(TimeoutProbe.receive, &retired);
    const other = try server.spawn(TimeoutProbe.receive, &survivor);
    try server.scheduleTimeout(old, 300, 1);
    try server.scheduleTimeout(other, 300, 2);
    try server.scheduleTimeout(old, 301, 3);
    try std.testing.expect(server.retire(old));
    try std.testing.expectError(error.UnknownHandle, server.scheduleTimeout(old, 0, 4));

    // Exercise numeric handle reuse without cycling through all local IDs.
    server.handles.next_local_id = @truncate(old);
    try std.testing.expectEqual(old, try server.spawn(TimeoutProbe.receive, &replacement));
    clock.nanoseconds = 302 * timer.tick_ns;
    try server.advanceTimers();
    try std.testing.expect(server.dispatchOne());
    try std.testing.expect(!server.dispatchOne());
    try std.testing.expectEqualSlices(i32, &.{2}, survivor.sessions[0..survivor.count]);
    try std.testing.expectEqual(0, retired.count);
    try std.testing.expectEqual(0, replacement.count);
}

test "a due timeout can retry an enqueue allocation failure without duplicate delivery" {
    var clock: ManualClock = .{};
    var probe: TimeoutProbe = .{};
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var server = Server.initWithClock(failing.allocator(), std.testing.io, 0, clock.source());
    defer server.deinit();
    const service = try server.spawn(TimeoutProbe.receive, &probe);
    const filler: Message = .{ .source = 0, .session = 0, .protocol = 0, .payload = "" };
    const capacity = server.handles.lookup(service).?.mailbox.buffer.len;
    for (0..capacity) |_| try server.send(service, filler);
    try server.scheduleTimeout(service, 1, 9);

    clock.nanoseconds = timer.tick_ns;
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, server.advanceTimers());
    try std.testing.expect(server.dispatchOne());
    try server.advanceTimers();
    try server.advanceTimers();
    while (server.dispatchOne()) {}
    try std.testing.expectEqualSlices(i32, &.{9}, probe.sessions[0..probe.count]);
}

test "shutdown supervisor retries a due timeout after a worker makes mailbox space" {
    const Probe = struct {
        const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } };
        entered: Io.Event = .unset,
        sampled: Io.Event = .unset,
        started: bool = false,
        responses: usize = 0,

        fn receive(server: *Server, _: u32, userdata: ?*anyopaque, message: Message) void {
            const probe: *@This() = @ptrCast(@alignCast(userdata.?));
            if (message.protocol == 1) probe.responses += 1;
            if (probe.started) return;
            probe.started = true;
            probe.entered.set(server.io);
            probe.sampled.waitTimeout(server.io, timeout) catch @panic("supervisor did not sample the clock");
        }
    };

    var clock: ManualClock = .{};
    var probe: Probe = .{};
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var server = Server.initWithClock(failing.allocator(), std.testing.io, 0, clock.source());
    defer server.deinit();
    const service = try server.spawn(Probe.receive, &probe);
    const capacity = server.handles.lookup(service).?.mailbox.buffer.len;
    const filler: Message = .{ .source = 0, .session = 0, .protocol = 0, .payload = "" };
    try server.scheduleTimeout(service, 1, 9);
    try server.send(service, filler);

    {
        const worker = try std.Thread.spawn(.{}, Server.runWorker, .{&server});
        defer worker.join();
        defer server.stop();
        defer probe.sampled.set(server.io);
        try probe.entered.waitTimeout(server.io, Probe.timeout);
        for (0..capacity) |_| try server.send(service, filler);
        failing.fail_index = failing.alloc_index;
        clock.nanoseconds = timer.tick_ns;
        clock.sampled = &probe.sampled;
        try server.stopWhenIdle();
    }
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(1, probe.responses);
}

test "retirement removes the handle while a worker still owns the C context" {
    const Probe = struct {
        const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } };

        io: Io,
        entered: Io.Event = .unset,
        resume_callback: Io.Event = .unset,
        released: Io.Event = .unset,
        calls: std.atomic.Value(usize) = .init(0),
        context_valid: bool = false,

        fn init(instance: *anyopaque, context: *CContext, _: ?[*:0]const u8) callconv(.c) c_int {
            skynet_callback(context, instance, receive);
            return 0;
        }

        fn receive(context: *CContext, userdata: ?*anyopaque, _: c_int, _: c_int, _: u32, data: ?*const anyopaque, size: usize) callconv(.c) c_int {
            const probe: *@This() = @ptrCast(@alignCast(userdata.?));
            if (probe.calls.fetchAdd(1, .monotonic) != 0) return 0;
            probe.entered.set(probe.io);
            probe.resume_callback.waitTimeout(probe.io, timeout) catch @panic("test did not release the in-flight callback");

            const bytes = @as([*]const u8, @ptrCast(data.?))[0..size];
            const reg = skynet_command(context, "REG", null).?;
            const service = skynet_current_handle();
            probe.context_valid = std.mem.eql(u8, bytes, "in flight") and
                std.mem.eql(u8, std.mem.span(reg), ":ff000001") and
                service == 0xff000001 and
                skynet_send(context, 0, service, 0, 0, null, 0) == -1;
            return 0;
        }

        fn observe(server: *Server, _: u32, userdata: ?*anyopaque, _: Message) void {
            const observed: *Io.Event = @ptrCast(@alignCast(userdata.?));
            observed.set(server.io);
        }

        fn release(instance: *anyopaque) callconv(.c) void {
            const probe: *@This() = @ptrCast(@alignCast(instance));
            probe.released.set(probe.io);
        }
    };

    var probe: Probe = .{ .io = std.testing.io };
    var observed: Io.Event = .unset;
    var server = Server.init(std.testing.allocator, probe.io, 0xff);
    defer server.deinit();
    const destination = try server.spawnC(&probe, Probe.init, Probe.release, null);
    const observer = try server.spawn(Probe.observe, &observed);
    const message: Message = .{ .source = 0, .session = 1, .protocol = 0, .payload = "in flight" };
    try server.send(destination, message);

    const worker = try std.Thread.spawn(.{}, Server.runWorker, .{&server});
    defer worker.join();
    const other = std.Thread.spawn(.{}, Server.runWorker, .{&server}) catch |err| {
        probe.resume_callback.set(probe.io);
        server.stop();
        return err;
    };
    defer other.join();
    defer server.stop();
    defer probe.resume_callback.set(probe.io);

    try probe.entered.waitTimeout(probe.io, Probe.timeout);
    try server.send(destination, message);
    try std.testing.expect(server.retire(destination));
    try std.testing.expectError(error.UnknownHandle, server.send(destination, message));
    try server.send(observer, message);
    try observed.waitTimeout(probe.io, Probe.timeout);
    try std.testing.expect(!probe.released.isSet());

    probe.resume_callback.set(probe.io);
    try probe.released.waitTimeout(probe.io, Probe.timeout);
    try std.testing.expect(probe.context_valid);
    try std.testing.expectEqual(1, probe.calls.load(.monotonic));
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
    var server = Server.init(std.testing.allocator, std.testing.io, 0);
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
    var server = Server.init(tracker.allocator(), std.testing.io, 0);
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
    var server = Server.init(std.testing.allocator, std.testing.io, 0);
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
        var server = Server.init(std.testing.allocator, std.testing.io, 0);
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
            var server = Server.init(allocator, std.testing.io, 0);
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
