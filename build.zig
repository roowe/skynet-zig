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
    const baseline = b.dependency("skynet_baseline", .{});
    const lua_source = baseline.path("3rd/lua");
    const headers = b.addWriteFiles().add("skynet_lua.h", "#include <lauxlib.h>\n#include <lualib.h>\n");
    const lua = b.addTranslateC(.{
        .root_source_file = headers,
        .target = target,
        .optimize = optimize,
    });
    lua.addIncludePath(lua_source);
    host.root_module.addImport("lua", lua.createModule());
    // The pinned Lua fork's string table and code cache use these inline headers.
    host.root_module.addIncludePath(baseline.path("skynet-src"));
    host.root_module.addCSourceFile(.{
        .file = baseline.path("3rd/lua/onelua.c"),
        .flags = &.{ "-DMAKE_LIB", if (target.result.os.tag == .macos) "-DLUA_USE_MACOSX" else "-DLUA_USE_LINUX" },
    });
    host.rdynamic = true;
    if (target.result.os.tag == .linux) {
        host.root_module.linkSystemLibrary("dl", .{});
        host.root_module.linkSystemLibrary("m", .{});
    }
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
    b.installFile("LICENSE.upstream-lua", "share/licenses/skynet-zig/LICENSE.upstream-lua");
    b.installFile("LICENSE.upstream-skynet", "share/licenses/skynet-zig/LICENSE.upstream-skynet");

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

    const configs = b.addWriteFiles();
    _ = configs.addCopyFile(plugin.getEmittedBin(), "cservice/config_probe.so");
    _ = configs.addCopyFile(b.path("examples/config.path"), "conf/config.path");
    _ = configs.addCopyFile(b.path("tests/config/nested/service.lua"), "conf/nested/service.lua");
    _ = configs.addCopyFile(b.path("tests/config/nested/values.lua"), "conf/nested/values.lua");
    const config = configs.addCopyFile(b.path("tests/config/startup.lua"), "conf/startup.lua");
    const configured = b.addRunArtifact(host);
    configured.setName("launch a C service from Lua config");
    configured.setCwd(configs.getDirectory());
    configured.setEnvironmentVariable("SKYNET_TEST_BOOTSTRAP_ARGUMENT", "word two");
    configured.addFileArg(config);
    configured.expectStdOutEqual("config launched\nconfig dispatched\n");
    test_step.dependOn(&configured.step);

    const example_config = configs.addCopyFile(b.path("examples/config"), "conf/original-example");
    const original = b.addRunArtifact(host);
    original.setName("load the unchanged upstream config and resolve its bootstrap");
    original.setCwd(configs.getDirectory());
    original.addFileArg(example_config);
    original.expectExitCode(1);
    original.expectStdErrMatch("Could not load snlua through cpath");
    test_step.dependOn(&original.step);

    for ([_]struct { file: []const u8, contents: []const u8, failure: []const u8 }{
        .{ .file = "bad-syntax", .contents = "thread =\n", .failure = "ConfigLoadFailed" },
        .{ .file = "bad-type", .contents = "thread = {}\n", .failure = "InvalidConfigValue" },
        .{ .file = "bad-workers", .contents = "thread = 0\n", .failure = "InvalidThreadCount" },
    }) |scenario| {
        const invalid = b.addRunArtifact(host);
        invalid.setName(b.fmt("reject Lua config {s}", .{scenario.file}));
        invalid.addFileArg(configs.add(scenario.file, scenario.contents));
        invalid.expectExitCode(1);
        invalid.expectStdErrMatch(scenario.failure);
        test_step.dependOn(&invalid.step);
    }
}

fn runPlugin(b: *std.Build, host: *std.Build.Step.Compile, plugin: *std.Build.Step.Compile, name: []const u8) *std.Build.Step.Run {
    const run = b.addRunArtifact(host);
    run.setName(b.fmt("run C plugin {s}", .{name}));
    run.addArg(name);
    run.addFileArg(plugin.getEmittedBin());
    return run;
}
