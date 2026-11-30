//! Mailbox and ready FIFO. The scheduler serializes every access to a
//! ready queue and its mailboxes. Once placed, a mailbox stays at the same
//! address until `deinit`, even when it is empty.
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const initial_capacity = 64;

/// The queue moves message records, but never copies or frees payload bytes.
pub const Message = struct {
    source: u32,
    session: i32,
    protocol: u8,
    payload: []const u8,
};

/// The server interprets the storage tag when delivering or freeing a payload.
pub const Envelope = struct {
    message: Message,
    storage: enum { zig, libc, absent } = .zig,
    socket_buffer: ?*anyopaque = null,
};

pub const Mailbox = struct {
    const State = enum { initializing, idle, queued, dispatching };

    handle: u32,
    allocator: Allocator,
    buffer: []Envelope,
    read_index: usize = 0,
    count: usize = 0,
    state: State = .initializing,
    next: ?*Mailbox = null,

    pub fn init(allocator: Allocator, handle: u32) Allocator.Error!Mailbox {
        return .{
            .handle = handle,
            .allocator = allocator,
            .buffer = try allocator.alloc(Envelope, initial_capacity),
        };
    }

    /// The caller must consume pending messages before destroying the mailbox.
    pub fn deinit(self: *Mailbox) void {
        assert(self.state == .idle or self.state == .initializing);
        assert(self.count == 0);
        self.allocator.free(self.buffer);
    }

    /// An empty pop returns the mailbox to idle. Popping the last message does not.
    pub fn pop(self: *Mailbox) ?Envelope {
        assert(self.state == .dispatching);
        if (self.count == 0) {
            self.state = .idle;
            return null;
        }
        const message = self.buffer[self.read_index];
        self.read_index = (self.read_index + 1) % self.buffer.len;
        self.count -= 1;
        return message;
    }

    fn push(self: *Mailbox, message: Envelope) Allocator.Error!void {
        if (self.count == self.buffer.len) try self.grow();
        const write_index = (self.read_index + self.count) % self.buffer.len;
        self.buffer[write_index] = message;
        self.count += 1;
    }

    fn grow(self: *Mailbox) Allocator.Error!void {
        const full = self.buffer;
        const larger = try self.allocator.alloc(Envelope, full.len * 2);
        const suffix = full[self.read_index..];
        @memcpy(larger[0..suffix.len], suffix);
        @memcpy(larger[suffix.len..full.len], full[0..self.read_index]);
        self.allocator.free(full);
        self.buffer = larger;
        self.read_index = 0;
    }
};

pub const ReadyQueue = struct {
    head: ?*Mailbox = null,
    tail: ?*Mailbox = null,

    /// Exclude an initializing service from scheduling until it is published.
    pub fn activate(self: *ReadyQueue, mailbox: *Mailbox) void {
        assert(mailbox.state == .initializing);
        self.append(mailbox);
    }

    /// On allocation failure the message is not enqueued.
    pub fn send(self: *ReadyQueue, mailbox: *Mailbox, message: Envelope) Allocator.Error!bool {
        try mailbox.push(message);
        return self.scheduleIfIdle(mailbox);
    }

    /// Schedule an idle mailbox even when there is no message to deliver.
    pub fn scheduleIfIdle(self: *ReadyQueue, mailbox: *Mailbox) bool {
        if (mailbox.state != .idle) return false;
        self.append(mailbox);
        return true;
    }

    pub fn isEmpty(self: *const ReadyQueue) bool {
        return self.head == null;
    }

    pub fn take(self: *ReadyQueue) ?*Mailbox {
        const mailbox = self.head orelse return null;
        self.head = mailbox.next;
        if (self.head == null) self.tail = null;
        mailbox.next = null;
        mailbox.state = .dispatching;
        return mailbox;
    }

    /// End a dispatch turn, giving the mailbox back to the FIFO if it still has work.
    pub fn finishTurn(self: *ReadyQueue, mailbox: *Mailbox) bool {
        assert(mailbox.state == .dispatching);
        if (mailbox.count == 0) {
            mailbox.state = .idle;
            return false;
        }
        self.append(mailbox);
        return true;
    }

    fn append(self: *ReadyQueue, mailbox: *Mailbox) void {
        mailbox.state = .queued;
        if (self.tail) |tail| {
            tail.next = mailbox;
        } else {
            self.head = mailbox;
        }
        self.tail = mailbox;
    }
};

fn testMessage(session: usize) Envelope {
    return .{ .message = .{ .source = 1, .session = @intCast(session), .protocol = 7, .payload = "message" } };
}

test "wrapped mailbox grows without changing message order" {
    var mailbox = try Mailbox.init(std.testing.allocator, 1);
    var ready: ReadyQueue = .{};
    ready.activate(&mailbox);
    try std.testing.expectEqual(&mailbox, ready.take().?);
    for (0..48) |i| _ = try ready.send(&mailbox, testMessage(i));
    for (0..32) |i| try std.testing.expectEqualDeep(testMessage(i), mailbox.pop().?);
    // The full buffer spans both sides of the ring when this burst forces growth.
    for (48..100) |i| _ = try ready.send(&mailbox, testMessage(i));
    for (32..100) |i| try std.testing.expectEqualDeep(testMessage(i), mailbox.pop().?);
    try std.testing.expectEqual(null, mailbox.pop());
    try std.testing.expectEqual(null, ready.take());
    mailbox.deinit();
}

test "ready FIFO publishes once and retains ownership until an empty pop" {
    var first = try Mailbox.init(std.testing.allocator, 1);
    var second = try Mailbox.init(std.testing.allocator, 2);
    var ready: ReadyQueue = .{};

    _ = try ready.send(&first, testMessage(1));
    try std.testing.expectEqual(null, ready.take());
    ready.activate(&first);
    ready.activate(&second);
    _ = try ready.send(&first, testMessage(2));
    try std.testing.expectEqual(&first, ready.take().?);
    try std.testing.expectEqualDeep(testMessage(1), first.pop().?);
    try std.testing.expect(ready.finishTurn(&first));
    try std.testing.expectEqual(&second, ready.take().?);
    try std.testing.expectEqual(null, second.pop());
    try std.testing.expectEqual(&first, ready.take().?);
    try std.testing.expectEqualDeep(testMessage(2), first.pop().?);

    _ = try ready.send(&first, testMessage(3));
    try std.testing.expectEqual(null, ready.take());
    try std.testing.expectEqualDeep(testMessage(3), first.pop().?);
    try std.testing.expectEqual(null, first.pop());

    _ = try ready.send(&first, testMessage(4));
    _ = try ready.send(&first, testMessage(5));
    try std.testing.expectEqual(&first, ready.take().?);
    try std.testing.expectEqual(null, ready.take());
    try std.testing.expectEqualDeep(testMessage(4), first.pop().?);
    try std.testing.expectEqualDeep(testMessage(5), first.pop().?);
    try std.testing.expectEqual(null, first.pop());
    first.deinit();
    second.deinit();
}

test "allocation failure does not enqueue or lose a message" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var mailbox = try Mailbox.init(failing.allocator(), 1);
    var ready: ReadyQueue = .{};
    ready.activate(&mailbox);
    for (0..initial_capacity) |i| _ = try ready.send(&mailbox, testMessage(i));
    try std.testing.expectError(error.OutOfMemory, ready.send(&mailbox, testMessage(initial_capacity)));
    try std.testing.expectEqual(&mailbox, ready.take().?);
    try std.testing.expectEqual(null, ready.take());
    for (0..initial_capacity) |i| try std.testing.expectEqualDeep(testMessage(i), mailbox.pop().?);
    try std.testing.expectEqual(null, mailbox.pop());
    mailbox.deinit();
}
