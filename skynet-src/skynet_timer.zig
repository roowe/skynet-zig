//! Centisecond clock and hierarchical timer wheel. Server serializes wheel access.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const List = std.DoublyLinkedList;
const assert = std.debug.assert;

pub const tick_ns = 10 * std.time.ns_per_ms;
const near_bits = 8;
const level_bits = 6;
const level_count = 4;
const near_size = 1 << near_bits;
const level_size = 1 << level_bits;

pub const Clock = struct {
    pub const Source = struct {
        context: ?*const anyopaque = null,
        read: *const fn (Io, ?*const anyopaque) Io.Timestamp = monotonic,

        fn monotonic(io: Io, _: ?*const anyopaque) Io.Timestamp {
            return Io.Clock.awake.now(io);
        }
    };

    source: Source,
    origin: Io.Timestamp,
    initial_centisecond: u64,

    pub fn init(io: Io, source: Source) Clock {
        const realtime = Io.Clock.real.now(io).nanoseconds;
        return .{
            .source = source,
            .origin = source.read(io, source.context),
            .initial_centisecond = @intCast(@divFloor(@mod(realtime, std.time.ns_per_s), tick_ns)),
        };
    }

    pub fn elapsed(self: Clock, io: Io) u64 {
        return @intCast(self.origin.durationTo(self.source.read(io, self.source.context)).nanoseconds);
    }

    pub fn now(self: Clock, io: Io) u64 {
        return self.initial_centisecond + self.elapsed(io) / tick_ns;
    }

    /// A live supervisor waits against the same monotonic clock used by the system source.
    pub fn timestamp(self: Clock, tick: u64) Io.Clock.Timestamp {
        const nanoseconds = @as(i96, tick) * tick_ns;
        return self.origin.addDuration(.fromNanoseconds(nanoseconds)).withClock(.awake);
    }
};

/// Keep the wheel and any targets with pending entries at stable addresses.
pub const Wheel = struct {
    pub const Target = struct { entries: List = .{} };
    pub const Entry = struct {
        target: *Target,
        session: i32,
        expires: u32,
        bucket: *List = undefined,
        bucket_node: List.Node = .{},
        target_node: List.Node = .{},
    };

    allocator: Allocator,
    tick: u64 = 0,
    count: usize = 0,
    near: [near_size]List = @splat(.{}),
    levels: [level_count][level_size]List = @splat(@splat(.{})),

    pub fn init(allocator: Allocator) Wheel {
        return .{ .allocator = allocator };
    }

    pub fn isEmpty(self: *const Wheel) bool {
        return self.count == 0;
    }

    pub fn schedule(self: *Wheel, target: *Target, deadline: u64, session: i32) Allocator.Error!void {
        assert(deadline > self.tick and deadline - self.tick <= @as(u64, std.math.maxInt(i32)) + 1);
        const entry = try self.allocator.create(Entry);
        entry.* = .{ .target = target, .session = session, .expires = @truncate(deadline) };
        target.entries.append(&entry.target_node);
        self.place(entry);
        self.count += 1;
    }

    pub fn cancel(self: *Wheel, target: *Target) void {
        while (target.entries.first) |node| self.remove(@fieldParentPtr("target_node", node));
    }

    pub fn remove(self: *Wheel, entry: *Entry) void {
        entry.bucket.remove(&entry.bucket_node);
        entry.target.entries.remove(&entry.target_node);
        self.allocator.destroy(entry);
        self.count -= 1;
    }

    /// Advance until there is an expired entry or the sampled tick is reached.
    /// The caller removes an entry only after its message has been accepted.
    pub fn firstDue(self: *Wheel, until: u64) ?*Entry {
        assert(until >= self.tick);
        while (!self.isEmpty()) {
            const bucket = &self.near[self.tick & (near_size - 1)];
            if (bucket.first) |node| return @fieldParentPtr("bucket_node", node);
            if (self.tick == until) return null;
            self.tick += 1;
            self.cascade();
        }
        self.tick = until;
        return null;
    }

    fn place(self: *Wheel, entry: *Entry) void {
        const current: u32 = @truncate(self.tick);
        const different = current ^ entry.expires;
        entry.bucket = bucket: {
            if (different < near_size) break :bucket &self.near[entry.expires & (near_size - 1)];
            inline for (0..level_count) |level| {
                const shift = near_bits + level * level_bits;
                if (different < (@as(u64, 1) << (shift + level_bits))) {
                    const index = (entry.expires >> shift) & (level_size - 1);
                    break :bucket &self.levels[level][index];
                }
            }
            unreachable;
        };
        entry.bucket.append(&entry.bucket_node);
    }

    fn cascade(self: *Wheel) void {
        const current: u32 = @truncate(self.tick);
        if (current & (near_size - 1) != 0) return;
        // At a shared boundary higher buckets move before lower buckets.
        inline for (0..level_count) |offset| {
            const level = level_count - 1 - offset;
            const shift = near_bits + level * level_bits;
            if (current & ((1 << shift) - 1) == 0) {
                const index = (current >> shift) & (level_size - 1);
                const bucket = &self.levels[level][index];
                while (bucket.popFirst()) |node| self.place(@fieldParentPtr("bucket_node", node));
            }
        }
    }
};

test "wheel crosses every level without delivering early or twice" {
    const allocator = std.testing.allocator;
    for ([_]u64{ 1 << 8, 1 << 14, 1 << 20, 1 << 26 }) |boundary| {
        var target: Wheel.Target = .{};
        var wheel = Wheel.init(allocator);
        defer wheel.cancel(&target);
        try std.testing.expectEqual(null, wheel.firstDue(boundary - 2));
        // The top level case must descend through intermediate buckets too.
        const offset: u64 = if (boundary == 1 << 26) (1 << 14) + near_size + 1 else 1;
        const expiry = boundary + offset;
        try wheel.schedule(&target, expiry, 7);
        try std.testing.expectEqual(null, wheel.firstDue(expiry - 1));
        const ready = wheel.firstDue(expiry).?;
        try std.testing.expectEqual(7, ready.session);
        try std.testing.expectEqual(&target, ready.target);
        wheel.remove(ready);
        try std.testing.expectEqual(null, wheel.firstDue(expiry));
        try std.testing.expectEqual(null, wheel.firstDue(expiry + 256));
    }
}

test "wheel delivers both sides of the 32-bit tick wrap" {
    const wrap = @as(u64, 1) << 32;
    var target: Wheel.Target = .{};
    var wheel = Wheel.init(std.testing.allocator);
    defer wheel.cancel(&target);
    try std.testing.expectEqual(null, wheel.firstDue(wrap - 3));
    try wheel.schedule(&target, wrap - 1, 1);
    try wheel.schedule(&target, wrap, 2);
    try wheel.schedule(&target, wrap + 1, 3);

    try std.testing.expectEqual(null, wheel.firstDue(wrap - 2));
    for (0..3) |i| {
        const ready = wheel.firstDue(wrap - 1 + i).?;
        try std.testing.expectEqual(@as(i32, @intCast(i + 1)), ready.session);
        wheel.remove(ready);
        try std.testing.expectEqual(null, wheel.firstDue(wrap - 1 + i));
    }
}
