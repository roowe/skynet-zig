const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const host = b.addExecutable(.{
        .name = "skynet",
        .root_module = b.createModule(.{
            .root_source_file = b.path("skynet-src/skynet_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    host.rdynamic = true;
    if (target.result.os.tag == .linux) host.root_module.linkSystemLibrary("dl", .{});
    if (target.result.os.tag == .macos) {
        // Mach-O dead stripping cannot see references from a future dlopen.
        for ([_][]const u8{
            "_skynet_callback",        "_skynet_command",      "_skynet_current_handle",    "_skynet_now",
            "_skynet_send",            "_skynet_socket_close", "_skynet_socket_connect",    "_skynet_socket_listen",
            "_skynet_socket_shutdown", "_skynet_socket_start", "_skynet_socket_sendbuffer",
        }) |symbol| {
            host.forceUndefinedSymbol(symbol);
        }
    }
    b.installArtifact(host);

    const tests = b.addTest(.{
        .name = "skynet-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("skynet-src/skynet_start.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const test_step = b.step("test", "Run the Zig unit tests and C plugin integration tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    const plugin = b.addLibrary(.{
        .name = "abi_probe",
        .linkage = .dynamic,
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    plugin.root_module.addIncludePath(b.path("tests/upstream-skynet"));
    plugin.root_module.addCSourceFile(.{ .file = b.path("tests/abi_probe.c"), .flags = &.{ "-Wall", "-Wextra", "-Werror" } });
    plugin.linker_allow_shlib_undefined = true;
    b.installArtifact(plugin);

    const dispatch = runPlugin(b, host, plugin, "test.abi_probe");
    dispatch.addArg("deliver");
    dispatch.expectStdOutEqual("create\ninit\ncopy\nretain\nrelease\n");
    test_step.dependOn(&dispatch.step);

    const init_failure = runPlugin(b, host, plugin, "abi_probe");
    init_failure.addArg("fail");
    init_failure.expectExitCode(1);
    init_failure.expectStdOutEqual("create\ninit\nrelease\n");
    init_failure.expectStdErrMatch("ModuleInitFailed");
    test_step.dependOn(&init_failure.step);

    const missing_init = runPlugin(b, host, plugin, "missing");
    missing_init.expectExitCode(1);
    missing_init.expectStdErrMatch("MissingInit");
    test_step.dependOn(&missing_init.step);

    const bare = runPlugin(b, host, plugin, "bare");
    bare.expectStdOutEqual("bare init\n");
    test_step.dependOn(&bare.step);

    const create_failure = runPlugin(b, host, plugin, "no_instance");
    create_failure.expectExitCode(1);
    create_failure.expectStdErrMatch("ModuleCreateFailed");
    test_step.dependOn(&create_failure.step);

    const timeouts = runPlugin(b, host, plugin, "timer_probe");
    timeouts.expectStdOutEqual("immediate\ntimer\ntimer release\n");
    test_step.dependOn(&timeouts.step);

    const sockets = runPlugin(b, host, plugin, "socket_probe");
    sockets.expectStdOutEqual("socket events delivered\nsocket release\n");
    test_step.dependOn(&sockets.step);
}

fn runPlugin(b: *std.Build, host: *std.Build.Step.Compile, plugin: *std.Build.Step.Compile, name: []const u8) *std.Build.Step.Run {
    const run = b.addRunArtifact(host);
    run.setName(b.fmt("run C plugin {s}", .{name}));
    run.addArg(name);
    run.addFileArg(plugin.getEmittedBin());
    return run;
}
