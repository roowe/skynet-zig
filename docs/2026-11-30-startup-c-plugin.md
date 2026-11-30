# 版本小结 · 启动与 C 插件

截至 2026-11-30，`skynet-zig` 已实现开发计划的**阶段 1「单线程内核」与阶段 2「启动与 C 插件」**。Zig 宿主可以启动一个 C 服务，分发本地消息直至就绪队列清空，然后释放服务、关闭动态库并退出。原版配置、长期运行的多线程节点和完整插件生态仍待接入。

## 对照范围

- Zig 实现取本仓库 `1707a94` 的 `skynet-src/`。目录中 6 个 `.zig` 文件分别对应对照目录的 17 个 C 实现中的 6 个，覆盖各自的单线程或启动子集。
- 功能对照取 `/Users/luoliwei/github/skynet/skynet-src`，当时检出 `codex/zig-timer` 的 [`0d842dd`](https://github.com/roowe/skynet/tree/0d842ddc1aeda00dd0318e1cb6963616a4dbe664/skynet-src)。该 checkout 保留 C 内核，并有一条 C 接入 Zig 时间轮的构建路径。正式迁移基线仍是[迁移清单](migration-map.md)中的 `cloudwu/skynet@a2c00da`。

## 已实现与剩余差距

| 功能 | Zig 当前行为 | 对照目录中的剩余功能 |
| --- | --- | --- |
| 启动与退出 | `skynet <module> <library-path> [parameter]` 启动单个 C 服务，固定本地节点 `harbor = 0`。循环在就绪队列清空时结束，依次释放服务与动态库。参见 [main](../skynet-src/skynet_main.zig#L5)、[start](../skynet-src/skynet_start.zig#L6)。 | `skynet_main.c` 读取 Lua 配置并初始化环境。`skynet_start.c` 启动 logger、bootstrap 和运行线程，空闲 worker 等待唤醒，退出时协调各线程和资源回收。 |
| C 模块装载 | 显式库路径 `dlopen`，按模块名解析必需的 `_init` 与可选的 `_create`、`_release`。处理创建和初始化失败。参见 [module](../skynet-src/skynet_module.zig#L13)、[spawnC](../skynet-src/skynet_server.zig#L81)。 | `skynet_module.c` 支持 `cpath` 模板搜索、模块缓存和 `_signal`。`skynet_server.c` 提供 `LAUNCH`，可在运行中创建更多服务。 |
| Handle 与服务生命周期 | 数字 handle 注册、查询、注销，保留高 8 位 harbor ID 和低 24 位本地 ID。注销后拒收新消息，待处理消息随邮箱释放，允许回调自退出。参见 [handle](../skynet-src/skynet_handle.zig#L8)、[retire](../skynet-src/skynet_server.zig#L133)。 | `skynet_handle.c` 支持本地服务命名、按名查询、批量注销和并发引用管理。`skynet_server.c` 在注销丢弃排队消息时回发 `PTYPE_ERROR`，并有退出监控通知。 |
| 邮箱与分发 | 每服务 FIFO，可回绕扩容。就绪队列去重，初始化完成后才允许分发，单线程每轮处理一条再交回就绪队列。参见 [MQ](../skynet-src/skynet_mq.zig#L23)、[dispatchOne](../skynet-src/skynet_server.zig#L142)。 | `skynet_mq.c` 与 `skynet_server.c` 支持多 worker 队列交接、按权重批量分发和邮箱过载报告。`skynet_start.c` 提供唤醒与停机协调。 |
| C 宿主 ABI | 导出 `skynet_send`、`skynet_callback`、`skynet_current_handle`、`skynet_command`。支持本地数字 handle、`REG` 查询自身 handle、`EXIT`、自动分配 session、复制发送、`DONTCOPY` 和回调接管 payload。允许初始化期间用 `NULL` context 加显式来源 handle 发送。参见 [ABI 实现](../skynet-src/skynet_server.zig#L223)。 | `skynet.h` 的 `skynet_sendname`、`skynet_queryname`、`skynet_isremote`、`skynet_error`、`skynet_now`、`skynet_debug_memory`，以及 `skynet_server.c` 的其余命令待补齐。现有测试使用基线头文件与 libc 分配路径。 |
| 定时 | 待接入。 | `skynet_timer.c` 提供时钟、`TIMEOUT` 到期投递和启动时间。对照分支的 Zig 构建通过 `SKYNET_ZIG_TIMER` 接入 `skynet_zig_timer.zig` 和 `skynet_timer_wheel.zig`，由 C 宿主推进 tick 并投递。 |
| 网络 | 待接入。 | `socket_server.c` 管理 TCP/UDP、fd、缓冲、epoll/kqueue。`skynet_socket.c` 将 I/O 事件投递为服务消息。 |
| 系统能力与跨节点 | 待接入。 | `skynet_env.c` 提供配置存储，`skynet_daemon.c` 管理后台进程与 PID 文件。`skynet_error.c`、`skynet_log.c` 和 `skynet_monitor.c` 提供日志与 worker 监控。`malloc_hook.c`、`mem_info.c` 提供分配钩子和内存统计。`skynet_harbor.c` 提供远端路由。 |

## 验收边界

- 阶段 1 由 Zig 用例验证两服务往返、FIFO、就绪去重、注销和 payload 释放。阶段 2 由使用基线上游头文件编译的 [`abi_probe.c`](../tests/abi_probe.c) 验证动态装载、消息拷贝与转移、回调、实例释放及失败路径。
- 本次在 macOS arm64、Zig 0.17.1 上复跑 Debug 和 ReleaseSafe，两种模式均通过 **12 项 Zig 单元测试 + 5 个 C 动态加载场景**。Linux arm64 结果见[迁移清单的既有验收记录](migration-map.md#c-实现--zig-文件)。
- [首版兼容验收](development-plan.md#首版验收)仍需运行原版 Lua 配置和示例、原版 C 服务、为原版构建的插件，以及原版与 Zig 节点双向互通。
- [开发计划](development-plan.md#实施顺序)的下一阶段是多 worker，验收跨服务并行、同服务回调串行、在途引用和唤醒退出。

```sh
ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-cache/global" zig build test --summary all
ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-cache/global" zig build test -Doptimize=ReleaseSafe --summary all
```
