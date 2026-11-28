const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_step = b.step("test", "Run the Skynet Zig unit tests");
    for ([_][]const u8{ "mq", "handle" }) |module| {
        const tests = b.addTest(.{
            .name = b.fmt("skynet-{s}-tests", .{module}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("skynet-src/skynet_{s}.zig", .{module})),
                .target = target,
                .optimize = optimize,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
}
