const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const tests = b.addTest(.{
        .name = "skynet-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("skynet-src/skynet_server.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.step("test", "Run the Skynet Zig unit tests").dependOn(&b.addRunArtifact(tests).step);
}
