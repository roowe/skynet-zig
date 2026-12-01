//! Caller-owned snapshot used by the original socketdriver's netstat API.
const std = @import("std");

pub const Info = extern struct {
    pub const Kind = enum(c_int) { listen = 1, tcp = 2, bound = 4, closing = 5 };

    id: c_int,
    type: Kind,
    @"opaque": u64,
    read: u64,
    write: u64,
    rtime: u64,
    wtime: u64,
    wbuffer: i64,
    reading: u8,
    writing: u8,
    name: [128]u8,
    next: ?*Info,
};

pub export fn socket_info_release(head: ?*Info) void {
    var it = head;
    while (it) |node| {
        it = node.next;
        std.c.free(node);
    }
}
