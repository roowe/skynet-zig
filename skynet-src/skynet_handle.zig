//! Table for numeric service handles. The scheduler serializes table access.
const std = @import("std");
const Allocator = std.mem.Allocator;
const max_local_id = std.math.maxInt(u24);

pub const NameBinding = struct {
    id: u32,
    text: [:0]const u8,
    // The name table and the caller's last command result each own a reference.
    references: u2 = 2,
};

/// Stores borrowed service pointers. The caller keeps them alive while
/// registered and controls cleanup after retirement or table teardown.
pub fn Table(comptime Service: type) type {
    return struct {
        const Self = @This();
        const Services = std.AutoHashMapUnmanaged(u32, *Service);

        allocator: Allocator,
        harbor_prefix: u32,
        next_local_id: u24 = 1,
        services: Services = .empty,
        names: std.array_hash_map.String(*NameBinding) = .empty,

        pub fn init(allocator: Allocator, harbor: u8) Self {
            return .{
                .allocator = allocator,
                .harbor_prefix = @as(u32, harbor) << 24,
            };
        }

        pub fn deinit(self: *Self) void {
            self.clearRetainingCapacity();
            self.names.deinit(self.allocator);
            self.services.deinit(self.allocator);
        }

        /// The caller releases its result reference when the command result is replaced.
        pub fn bind(self: *Self, name: []const u8, id: u32) Allocator.Error!?*NameBinding {
            if (name.len == 0 or !self.services.contains(id) or self.names.contains(name)) return null;
            const text = try self.allocator.dupeSentinel(u8, name, 0);
            errdefer self.allocator.free(text);
            const binding = try self.allocator.create(NameBinding);
            errdefer self.allocator.destroy(binding);
            binding.* = .{ .id = id, .text = text };
            try self.names.putNoClobber(self.allocator, text, binding);
            return binding;
        }

        pub fn releaseName(self: *Self, binding: *NameBinding) void {
            binding.references -= 1;
            if (binding.references == 0) {
                self.allocator.free(binding.text);
                self.allocator.destroy(binding);
            }
        }

        pub fn findName(self: *const Self, name: []const u8) ?u32 {
            const binding = self.names.get(name) orelse return null;
            return binding.id;
        }

        /// Retired IDs can be reused when the local ID sequence wraps.
        pub fn register(self: *Self, service: *Service) (Allocator.Error || error{HandleExhausted})!u32 {
            if (self.services.count() == max_local_id) return error.HandleExhausted;

            var local_id = self.next_local_id;
            while (self.services.contains(self.harbor_prefix | local_id)) {
                local_id = successor(local_id);
            }
            const handle = self.harbor_prefix | local_id;
            try self.services.putNoClobber(self.allocator, handle, service);
            self.next_local_id = successor(local_id);
            return handle;
        }

        /// Use the pointer under the scheduler lock unless the caller
        /// independently owns the service (for example, its dispatch turn).
        pub fn lookup(self: *const Self, handle: u32) ?*Service {
            return self.services.get(handle);
        }

        pub fn retire(self: *Self, handle: u32) ?*Service {
            const entry = self.services.fetchRemove(handle) orelse return null;
            var i = self.names.count();
            while (i > 0) {
                i -= 1;
                const binding = self.names.values()[i];
                if (binding.id == handle) {
                    self.names.swapRemoveAt(i);
                    self.releaseName(binding);
                }
            }
            return entry.value;
        }

        /// The iterator is valid until the next mutation of the table.
        pub fn valueIterator(self: *const Self) Services.ValueIterator {
            return self.services.valueIterator();
        }

        pub fn clearRetainingCapacity(self: *Self) void {
            for (self.names.values()) |binding| self.releaseName(binding);
            self.names.clearRetainingCapacity();
            self.services.clearRetainingCapacity();
        }

        fn successor(local_id: u24) u24 {
            return if (local_id == max_local_id) 1 else local_id + 1;
        }
    };
}

test "failed binding and handle reuse leave no stale local names" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var table = Table(u32).init(failing.allocator(), 0);
    defer table.deinit();
    var service: u32 = 0;
    const id = try table.register(&service);
    failing.fail_index = failing.alloc_index + 2;
    try std.testing.expectError(error.OutOfMemory, table.bind("worker", id));
    try std.testing.expectEqual(null, table.findName("worker"));
    failing.fail_index = std.math.maxInt(usize);
    const worker = (try table.bind("worker", id)).?;
    defer table.releaseName(worker);
    const alias = (try table.bind("alias", id)).?;
    defer table.releaseName(alias);
    try std.testing.expectEqual(&service, table.retire(id).?);
    table.next_local_id = @truncate(id);
    try std.testing.expectEqual(id, try table.register(&service));
    try std.testing.expectEqual(null, table.findName("worker"));
    try std.testing.expectEqual(null, table.findName("alias"));
    const replacement = (try table.bind("worker", id)).?;
    defer table.releaseName(replacement);
    try std.testing.expectEqualStrings("worker", worker.text);
}

test "registration and retirement use the full numeric handle" {
    var table = Table(u32).init(std.testing.allocator, 0x2a);
    defer table.deinit();

    var first: u32 = 10;
    var second: u32 = 20;
    const first_handle = try table.register(&first);
    const second_handle = try table.register(&second);

    try std.testing.expectEqual(0x2a000001, first_handle);
    try std.testing.expectEqual(0x2a000002, second_handle);
    try std.testing.expectEqual(&first, table.lookup(first_handle).?);
    try std.testing.expectEqual(&second, table.lookup(second_handle).?);
    try std.testing.expectEqual(null, table.lookup(0x2a000000));
    try std.testing.expectEqual(null, table.lookup(0x2b000001));
    try std.testing.expectEqual(null, table.retire(0x2b000001));

    try std.testing.expectEqual(&first, table.retire(first_handle).?);
    try std.testing.expectEqual(null, table.lookup(first_handle));
    try std.testing.expectEqual(null, table.retire(first_handle));

    const replacement = try table.register(&first);
    try std.testing.expectEqual(0x2a000003, replacement);
    try std.testing.expectEqual(null, table.lookup(first_handle));
    try std.testing.expectEqual(&second, table.lookup(second_handle).?);
    try std.testing.expectEqual(&first, table.lookup(replacement).?);
}

test "live handles still resolve after the table grows" {
    var table = Table(u32).init(std.testing.allocator, 0);
    defer table.deinit();

    var services: [128]u32 = undefined;
    var handles: [services.len]u32 = undefined;
    for (&services, &handles, 0..) |*service, *handle, i| {
        service.* = @intCast(i);
        handle.* = try table.register(service);
    }
    for (&services, handles) |*service, handle| {
        try std.testing.expectEqual(service, table.lookup(handle).?);
    }
    try std.testing.expectEqual(null, table.lookup(0));
}

test "local ID wrap skips zero and IDs still in use" {
    var table = Table(u32).init(std.testing.allocator, 0xff);
    defer table.deinit();

    var first: u32 = 1;
    var last: u32 = 2;
    var after_wrap: u32 = 3;
    const first_handle = try table.register(&first);
    table.next_local_id = max_local_id;
    const last_handle = try table.register(&last);
    const wrapped_handle = try table.register(&after_wrap);

    try std.testing.expectEqual(0xffffffff, last_handle);
    try std.testing.expectEqual(0xff000002, wrapped_handle);
    try std.testing.expectEqual(&first, table.lookup(first_handle).?);
    try std.testing.expectEqual(&last, table.lookup(last_handle).?);
    try std.testing.expectEqual(&after_wrap, table.lookup(wrapped_handle).?);
    try std.testing.expectEqual(null, table.lookup(0xff000000));
}

test "failed allocation leaves existing registrations and the next ID intact" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var table = Table(u32).init(failing.allocator(), 0);
    defer table.deinit();

    var services: [128]u32 = undefined;
    var handles: [services.len]u32 = undefined;
    var count: usize = 0;
    for (&services, &handles) |*service, *handle| {
        service.* = @intCast(count);
        handle.* = table.register(service) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            break;
        };
        count += 1;
    }
    try std.testing.expect(count > 0 and count < services.len);
    for (services[0..count], handles[0..count]) |*service, handle| {
        try std.testing.expectEqual(service, table.lookup(handle).?);
    }
    const next_handle: u32 = @intCast(count + 1);
    try std.testing.expectEqual(null, table.lookup(next_handle));

    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(next_handle, try table.register(&services[count]));
    try std.testing.expectEqual(&services[count], table.lookup(next_handle).?);
}
