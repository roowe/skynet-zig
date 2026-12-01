# 版本小结 · 多 worker、定时与 TCP

截至 2026-12-01，`skynet-zig` 已跑通**单节点 C 插件、多 worker、定时响应和本地 TCP 事件投递**。按[开发计划](development-plan.md#实施顺序)，当前达到阶段 5 的 TCP 验收范围。完整网络接口、原版 Lua 启动和跨节点兼容仍待接入。

本次比较 Zig [`a164e11`](https://github.com/roowe/skynet-zig/tree/a164e1152d1b4fa6b8e75151bf2b5fc052ef856c/skynet-src) 与 `/Users/luoliwei/github/skynet/skynet-src` 的 [`0d842dd`](https://github.com/roowe/skynet/tree/0d842ddc1aeda00dd0318e1cb6963616a4dbe664/skynet-src)。对照 checkout 保留 C 宿主并附带可选的 Zig 时间轮。正式迁移仍以 [`a2c00da`](migration-map.md) 为基线。[启动与 C 插件小结](2026-11-30-startup-c-plugin.md)记录阶段 1–2 的快照。

## 功能差距

| 功能 | Zig 当前实现 | 与 C 宿主的差距 |
| --- | --- | --- |
| 启动与停机 | `skynet <module> <library-path> [parameter]` 加载一个 C 启动服务，固定 `harbor = 0`。启动两个 worker 和一个 socket 线程，启动线程推进时钟。就绪工作、在途回调、定时器和 socket 都排空后停机。 | 原版从 Lua 配置启动 logger 与 bootstrap，支持配置 worker 数和节点参数。临时空闲时可保持节点运行，线程退出由存活服务计数驱动。Zig 尚未接入原版配置和守护进程。 |
| 本地消息与多 worker | 每服务 FIFO。不同服务的回调可并行，同一服务的回调串行。注销立即摘除数字 handle，在途回调结束后回收实例。 | 服务命名和按名发送、运行中通过 `LAUNCH` 启动 C 模块、批量注销、退出通知和丢弃消息时的 `PTYPE_ERROR` 待接。C 可按权重批量分发，Zig 每轮处理一条。 |
| 共享数据与锁 | handle 表、服务邮箱、就绪队列、时间轮和 socket 状态共用 `Server.mutex`，服务回调在锁外执行。 | C 按资源分锁，依靠 `Context` 原子引用计数保留在途引用。Zig 依赖调度锁和邮箱的独占分发权。两种实现的吞吐、尾延迟与锁等待尚待实测。见[共享数据与锁](2026-12-01-worker-shared-state.md)。 |
| 定时 | `TIMEOUT`、`skynet_now()` 和 10 ms 时间轮。非正延迟立即投递，正延迟等待完整请求时长。注销取消该服务未到期的定时器。 | C 由专用 timer 线程推进节点时钟。延迟按当前 tick 安排，记录目标 handle，到期尝试投递。Zig 尚缺原版启动时间及线程 CPU 计时。 |
| TCP 与 socket 事件 | 数字地址监听、连接、`start`、`sendbuffer`、`close`、`shutdown`。支持部分写入后的 FIFO 续写、排空关闭和 fd 回收。C 插件通过 `PTYPE_SOCKET` 收到连接、接受、数据和关闭事件。 | 网络功能仍是 TCP 子集。域名解析、UDP、绑定外部 fd、暂停、低优先级写、socket 统计及完整半关闭语义待接。当前读到 EOF 后关闭连接。Linux epoll 与 macOS kqueue 都有 IPv4 回环验收。 |
| C 模块与宿主 ABI | `dlopen` 指定路径，解析 `_init` 和可选的 `_create`、`_release`。宿主提供 `skynet_send`、`skynet_callback`、`skynet_current_handle`、`skynet_now`、`REG` 查询自身 handle、`EXIT`、`TIMEOUT` 和上述 TCP 接口。 | `cpath` 搜索、模块缓存、`_signal`、剩余宿主符号和命令未齐。ABI 证据来自使用基线上游头文件构建的测试插件。原版 C 服务和为原版构建的插件仍待验收。 |
| Lua 与系统能力 | 仓库保留原版 Lua 库、扩展、系统服务、C 服务和示例。 | 尚未接通 `snlua`、原版 Lua 配置及示例。环境配置存储、logger、服务消息日志、worker 监控和按服务统计内存仍待接。 |
| 跨节点 | 当前验证范围是本地节点。 | gate、harbor 和原版 cluster 待接入。原版与 Zig 之间的双向报文及路由互通待验收。 |

实现入口见 [Zig 启停](https://github.com/roowe/skynet-zig/blob/a164e1152d1b4fa6b8e75151bf2b5fc052ef856c/skynet-src/skynet_start.zig#L9)、[Zig TCP ABI](https://github.com/roowe/skynet-zig/blob/a164e1152d1b4fa6b8e75151bf2b5fc052ef856c/skynet-src/skynet_socket.zig#L69)、[C 启停](https://github.com/roowe/skynet/blob/0d842ddc1aeda00dd0318e1cb6963616a4dbe664/skynet-src/skynet_start.c#L266)及[逐文件迁移清单](migration-map.md)。

## 验收与后续范围

本次在 macOS arm64、Zig 0.17.1 上复跑，Debug 和 ReleaseSafe 各通过 **25 项 Zig 测试、7 个 C 插件场景**。覆盖跨服务并行、同服务 FIFO、在途注销、定时重试、TCP 回环及连接完成前请求排空关闭。

```sh
ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-cache/global" zig build test --summary all
ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-cache/global" zig build test -Doptimize=ReleaseSafe --summary all
```

迁移清单记录了 macOS arm64 和 Ubuntu 22.04 arm64 的 TCP 回环与插件验收。之后补入的「连接完成前请求关闭，再排空已接受写入」用例在清单中有 macOS 复验记录。见[阶段 5 验收记录](migration-map.md#c-实现--zig-文件)。

下一阶段是原版配置、`snlua` 与系统模块。首版发布还需完成原版 Lua 应用、原版 C 服务、为原版构建的插件和跨节点协议四类验收。见[首版验收](development-plan.md#首版验收)。
