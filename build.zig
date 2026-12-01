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
    const lua_api = lua.createModule();
    host.root_module.addImport("lua", lua_api);
    host.root_module.addImport("snlua", b.createModule(.{
        .root_source_file = b.path("service-src/service_snlua.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "lua", .module = lua_api }},
    }));
    // The pinned Lua fork's string table and code cache use these inline headers.
    host.root_module.addIncludePath(baseline.path("skynet-src"));
    host.root_module.addCSourceFile(.{
        .file = b.path("compat/lua_service_state.c"),
        .flags = &.{ "-DMAKE_LIB", if (target.result.os.tag == .macos) "-DLUA_USE_MACOSX" else "-DLUA_USE_LINUX" },
    });
    host.root_module.addIncludePath(lua_source);
    host.root_module.addCSourceFiles(.{ .files = &.{
        "lualib-src/lua-skynet.c",
        "lualib-src/lua-seri.c",
        "lualib-src/sproto/lsproto.c",
        "lualib-src/sproto/sproto.c",
        "compat/skynet_error_varargs.c",
        "compat/lua_socketdriver.c",
    } });
    host.root_module.addCSourceFiles(.{
        .root = baseline.path("3rd/lpeg"),
        .files = &.{ "lpcap.c", "lpcode.c", "lpcset.c", "lpprint.c", "lptree.c", "lpvm.c" },
    });
    host.rdynamic = true;
    if (target.result.os.tag == .linux) {
        host.root_module.linkSystemLibrary("dl", .{});
        host.root_module.linkSystemLibrary("m", .{});
    }
    if (target.result.os.tag == .macos) {
        // Keep public Lua and Skynet APIs for modules resolved by dlopen.
        host.link_gc_sections = false;
    }
    b.installArtifact(host);
    b.installFile("LICENSE.upstream-lua", "share/licenses/skynet-zig/LICENSE.upstream-lua");
    b.installFile("LICENSE.upstream-skynet", "share/licenses/skynet-zig/LICENSE.upstream-skynet");
    b.installFile("LICENSE.upstream-lpeg", "share/licenses/skynet-zig/LICENSE.upstream-lpeg");
    b.installFile("LICENSE.upstream-sproto", "share/licenses/skynet-zig/LICENSE.upstream-sproto");

    const tests = b.addTest(.{
        .name = "skynet-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("skynet-src/skynet_start.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const test_step = b.step("test", "Run Zig unit tests and host integration tests");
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

    _ = configs.addCopyDirectory(b.path("lualib"), "lualib", .{});
    _ = configs.addCopyDirectory(b.path("tests/lua"), "lua", .{});
    _ = configs.addCopyFile(b.path("service/launcher.lua"), "service/launcher.lua");
    _ = configs.addCopyFile(plugin.getEmittedBin(), "cservice/named_probe.so");
    _ = configs.addCopyFile(plugin.getEmittedBin(), "cservice/idle_probe.so");
    const lua_probe = b.addLibrary(.{
        .name = "lua_probe",
        .linkage = .dynamic,
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    lua_probe.root_module.addIncludePath(lua_source);
    lua_probe.root_module.addCSourceFile(.{ .file = b.path("tests/lua_probe.c"), .flags = &.{ "-Wall", "-Wextra", "-Werror" } });
    lua_probe.linker_allow_shlib_undefined = true;
    _ = configs.addCopyFile(lua_probe.getEmittedBin(), "luaclib/lua_probe.so");

    const lua_config = configs.addCopyFile(b.path("tests/config/lua_service.lua"), "conf/lua_service.lua");
    const lua_service = b.addRunArtifact(host);
    lua_service.setName("dispatch Lua calls and timeouts through the original Skynet libraries");
    lua_service.setCwd(configs.getDirectory());
    lua_service.addFileArg(lua_config);
    lua_service.expectStdOutEqual("lua mailbox replied and timer fired\nlua state closed\n");
    lua_service.expectStdErrMatch("lua core log 42");
    test_step.dependOn(&lua_service.step);

    const family = b.addRunArtifact(host);
    family.setName("launch and address local Lua and C services");
    family.setCwd(configs.getDirectory());
    family.addFileArg(configs.addCopyFile(b.path("tests/config/local-services.lua"), "conf/local-services.lua"));
    family.expectStdOutEqual("local services passed\n");
    family.expectStdErrMatch("absent_child.lua");
    family.expectStdErrMatch("Lua warning: named child ready");
    test_step.dependOn(&family.step);

    _ = configs.addCopyFile(b.path("examples/proto.lua"), "examples/proto.lua");
    _ = configs.addCopyFile(b.path("examples/protoloader.lua"), "examples/protoloader.lua");
    const protocols = b.addRunArtifact(host);
    protocols.setName("load the example protocols across services and exchange sproto packets");
    protocols.setCwd(configs.getDirectory());
    protocols.addFileArg(configs.addCopyFile(b.path("tests/config/protocols.lua"), "conf/protocols.lua"));
    protocols.expectStdOutEqual("example protocols passed\n");
    test_step.dependOn(&protocols.step);

    const tcp = b.addRunArtifact(host);
    tcp.setName("exchange TCP data between Lua services through the original socket library");
    tcp.setCwd(configs.getDirectory());
    tcp.addFileArg(configs.add("conf/lua-tcp", "include 'local-services.lua'\nbootstrap = 'snlua tcp'\n"));
    tcp.setStdIn(.{ .bytes = "socket stdin\n" });
    tcp.expectStdOutEqual("lua TCP passed\n");
    tcp.expectStdErrMatch("Resume socket");
    test_step.dependOn(&tcp.step);

    for ([_]struct { name: []const u8, setting: []const u8, diagnostic: []const u8, output: []const u8 = "" }{
        .{ .name = "missing-loader", .setting = "lualoader = './missing-loader.lua'", .diagnostic = "cannot open ./missing-loader.lua" },
        .{ .name = "missing-service", .setting = "bootstrap = 'snlua absent_service'", .diagnostic = "./lua/absent_service.lua" },
        .{
            .name = "require-failure",
            .setting = "bootstrap = 'snlua load_failure'",
            .diagnostic = "module 'missing_snlua_extension' not found",
            .output = "failed lua state closed\n",
        },
        .{
            .name = "bootstrap-child-failure",
            .setting = "bootstrap = 'snlua bootstrap_failure'",
            .diagnostic = "bootstrap failed after launching a child",
            .output = "idle child released\n",
        },
    }) |scenario| {
        const failure = b.addRunArtifact(host);
        failure.setName(b.fmt("report snlua {s}", .{scenario.name}));
        failure.setCwd(configs.getDirectory());
        failure.addFileArg(configs.add(b.fmt("conf/{s}", .{scenario.name}), b.fmt("include 'lua_service.lua'\n{s}\n", .{scenario.setting})));
        failure.expectExitCode(1);
        failure.expectStdOutEqual(scenario.output);
        failure.expectStdErrMatch("snlua loader error:");
        failure.expectStdErrMatch(scenario.diagnostic);
        failure.expectStdErrMatch("ModuleInitFailed");
        test_step.dependOn(&failure.step);
    }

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
