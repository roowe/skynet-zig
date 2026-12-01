//! Append-only service environment. The scheduler lock guards runtime access.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Environment = struct {
    values: std.StringHashMapUnmanaged([:0]u8) = .empty,

    pub fn deinit(self: *Environment, allocator: Allocator) void {
        var entries = self.values.iterator();
        while (entries.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        self.values.deinit(allocator);
    }

    /// The returned string remains valid through later inserts.
    pub fn get(self: *const Environment, key: []const u8) ?[:0]const u8 {
        return self.values.get(key);
    }

    /// Keep an existing setting so clients can retain pointers to its value.
    pub fn set(self: *Environment, allocator: Allocator, key: []const u8, value: []const u8) Allocator.Error!bool {
        if (self.values.contains(key)) return false;
        const owned_key = try allocator.dupe(u8, key);
        errdefer allocator.free(owned_key);
        const owned_value = try allocator.dupeSentinel(u8, value, 0);
        errdefer allocator.free(owned_value);
        try self.values.putNoClobber(allocator, owned_key, owned_value);
        return true;
    }
};

test "environment keeps values stable across insertions and rejects replacement" {
    const allocator = std.testing.allocator;
    var env: Environment = .{};
    defer env.deinit(allocator);
    try std.testing.expect(try env.set(allocator, "first", "original"));
    const original = env.get("first").?;
    for (0..50) |i| {
        var buffer: [8]u8 = undefined;
        const key = try std.fmt.bufPrint(&buffer, "{d}", .{i});
        try std.testing.expect(try env.set(allocator, key, key));
    }
    try std.testing.expect(!try env.set(allocator, "first", "replacement"));
    try std.testing.expectEqual(original.ptr, env.get("first").?.ptr);
    try std.testing.expectEqualStrings("original", original);
    try std.testing.expectEqualStrings("49", env.get("49").?);
    try std.testing.expectEqual(null, env.get("missing"));
}
