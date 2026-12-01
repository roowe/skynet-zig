//! Bootstrap a C service, start workers, then join them at node shutdown.
const std = @import("std");
const Environment = @import("skynet_env.zig").Environment;
const Module = @import("skynet_module.zig").Module;
const runtime = @import("skynet_server.zig");
const Server = runtime.Server;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub fn run(allocator: Allocator, io: Io, name: []const u8, path: [*:0]const u8, args: ?[*:0]const u8) !void {
    const module = try Module.open(allocator, name, path);
    return runModule(allocator, io, module, args, .{});
}

pub const Options = struct {
    harbor: u8 = 0,
    thread: u16 = 2,
    environment: ?*Environment = null,
};

pub fn runConfigured(allocator: Allocator, io: Io, name: []const u8, cpath: []const u8, args: [*:0]const u8, options: Options) !void {
    const Snlua = @import("snlua").Service(runtime);
    const module = if (std.mem.eql(u8, name, "snlua"))
        Module{ .create = Snlua.create, .initialize = Snlua.initialize, .release = Snlua.release }
    else
        try Module.search(allocator, name, cpath);
    return runModule(allocator, io, module, args, options);
}

fn runModule(allocator: Allocator, io: Io, module: Module, args: ?[*:0]const u8, options: Options) !void {
    defer module.close();
    var server = Server.init(allocator, io, options.harbor);
    defer server.deinit();
    if (options.environment) |initial| {
        std.mem.swap(Environment, initial, &server.environment);
    }
    try server.enableNetwork();

    const instance = try module.createInstance();
    _ = try server.spawnC(instance, module.initialize, module.release, args);
    const workers = try Workers.start(allocator, &server, options.thread);
    defer workers.join();
    errdefer server.stop();
    const socket_thread = try std.Thread.spawn(.{}, Server.runSockets, .{&server});
    defer {
        server.stop();
        socket_thread.join();
    }
    try server.stopWhenIdle();
}

const Workers = struct {
    allocator: Allocator,
    threads: []std.Thread,

    fn start(allocator: Allocator, server: *Server, count: u16) !Workers {
        std.debug.assert(count > 0);
        const threads = try allocator.alloc(std.Thread, count);
        errdefer allocator.free(threads);

        var started: usize = 0;
        errdefer {
            server.stop();
            for (threads[0..started]) |thread| thread.join();
        }
        for (threads) |*thread| {
            thread.* = try std.Thread.spawn(.{}, Server.runWorker, .{server});
            started += 1;
        }
        return .{ .allocator = allocator, .threads = threads };
    }

    /// The caller requests a stop before joining.
    fn join(self: Workers) void {
        for (self.threads) |thread| thread.join();
        self.allocator.free(self.threads);
    }
};

const test_timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } };
const test_message: runtime.Message = .{ .source = 0, .session = 1, .protocol = 0, .payload = "test" };

test "two workers overlap different services and serialize one mailbox in FIFO order" {
    const Service = struct {
        entered: Io.Event = .unset,
        resume_first: Io.Event = .unset,
        calls: std.atomic.Value(usize) = .init(0),
        active: std.atomic.Value(usize) = .init(0),
        overlap: std.atomic.Value(bool) = .init(false),
        sessions: [3]i32 = undefined,

        fn receive(server: *Server, _: u32, userdata: ?*anyopaque, message: runtime.Message) void {
            const service: *@This() = @ptrCast(@alignCast(userdata.?));
            if (service.active.fetchAdd(1, .monotonic) != 0) service.overlap.store(true, .monotonic);
            defer _ = service.active.fetchSub(1, .monotonic);
            const arrival = service.calls.fetchAdd(1, .monotonic);
            service.sessions[arrival] = message.session;
            if (arrival == 0) {
                service.entered.set(server.io);
                service.resume_first.waitTimeout(server.io, test_timeout) catch @panic("test did not release the first service");
            }
        }
    };

    var first: Service = .{};
    var second: Io.Event = .unset;
    var server = Server.init(std.testing.allocator, std.testing.io, 0);
    defer server.deinit();
    const first_handle = try server.spawn(Service.receive, &first);
    const second_handle = try server.spawn(notify, &second);

    {
        const workers = try Workers.start(std.testing.allocator, &server, 2);
        defer workers.join();
        defer server.stop();
        defer first.resume_first.set(server.io);

        try server.awaitParkedWorkersForTest(2, test_timeout);
        try server.send(first_handle, test_message);
        try first.entered.waitTimeout(server.io, test_timeout);
        for (2..4) |session| {
            var message = test_message;
            message.session = @intCast(session);
            try server.send(first_handle, message);
        }
        try server.send(second_handle, test_message);

        try second.waitTimeout(server.io, test_timeout);
        try std.testing.expectEqual(1, first.calls.load(.monotonic));
        first.resume_first.set(server.io);
        try server.awaitParkedWorkersForTest(2, test_timeout);
    }
    try std.testing.expect(!first.overlap.load(.monotonic));
    try std.testing.expectEqual(3, first.calls.load(.monotonic));
    try std.testing.expectEqualSlices(i32, &.{ 1, 2, 3 }, &first.sessions);
}

test "parked workers wake on a new message and all join after stop" {
    var received: Io.Event = .unset;
    var server = Server.init(std.testing.allocator, std.testing.io, 0);
    defer server.deinit();
    const destination = try server.spawn(notify, &received);
    const workers = try Workers.start(std.testing.allocator, &server, 2);
    defer workers.join();
    defer server.stop();

    try server.awaitParkedWorkersForTest(2, test_timeout);
    try server.send(destination, test_message);
    try received.waitTimeout(server.io, test_timeout);
    try server.awaitParkedWorkersForTest(2, test_timeout);
    try server.stopWhenIdle();
    try std.testing.expectError(error.ServerStopped, server.send(destination, test_message));
}

fn notify(server: *Server, _: u32, userdata: ?*anyopaque, _: runtime.Message) void {
    const event: *Io.Event = @ptrCast(@alignCast(userdata.?));
    event.set(server.io);
}
