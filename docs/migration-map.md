# 文件迁移清单

基线：cloudwu/skynet 默认分支 `master` 在 2026-11-28 核验的 HEAD，[a2c00da](https://github.com/cloudwu/skynet/commit/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f)。此后固定到该提交，不随 `master` 漂移。

范围：该提交的 `skynet-src/` 和 `service-src/`（21 个 C 实现、27 个头文件）。`3rd/`、`lualib*/`、`service/` 不在首轮内核迁移范围。阶段见[开发计划](development-plan.md)。

状态为 **未开始 / 部分 / 通过 / 暂缓**。只有该行约定范围已经实现且有测试证据才标「通过」。同一文件跨阶段实现时，注明已通过与剩余的行为；暂缓不计入已迁移。

## C 实现 → Zig 文件

| 上游文件 | Zig 目标 | 阶段 | 职责 | 状态 |
| --- | --- | --- | --- | --- |
| [service-src/service_gate.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/service-src/service_gate.c) | `service-src/service_gate.zig` | 待评估 | 网关；不属于单节点内核验收 | 暂缓 |
| [service-src/service_harbor.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/service-src/service_harbor.c) | `service-src/service_harbor.zig` | 待评估 | 跨节点转发系统模块 | 暂缓 |
| [service-src/service_logger.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/service-src/service_logger.c) | `service-src/service_logger.zig` | 6 | 系统 logger | 未开始 |
| [service-src/service_snlua.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/service-src/service_snlua.c) | `service-src/service_snlua.zig` | 待评估 | Lua 服务适配层 | 暂缓 |
| [skynet-src/malloc_hook.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/malloc_hook.c) | `skynet-src/malloc_hook.zig` | 待评估 | C 分配器钩子的职责是否需要 Zig 等价物 | 暂缓 |
| [skynet-src/mem_info.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/mem_info.c) | `skynet-src/mem_info.zig` | 待评估 | 按服务统计内存；旧书无独立文件行 | 暂缓 |
| [skynet-src/skynet_daemon.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_daemon.c) | `skynet-src/skynet_daemon.zig` | 待评估 | 守护进程与 PID 文件 | 暂缓 |
| [skynet-src/skynet_env.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_env.c) | `skynet-src/skynet_env.zig` | 6 | 启动配置存储 | 未开始 |
| [skynet-src/skynet_error.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_error.c) | `skynet-src/skynet_error.zig` | 6 | 日志消息入口 | 未开始 |
| [skynet-src/skynet_handle.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_handle.c) | `skynet-src/skynet_handle.zig` | 1 | 服务登记、查询、注销 | 未开始 |
| [skynet-src/skynet_harbor.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_harbor.c) | `skynet-src/skynet_harbor.zig` | 待评估 | 远端服务路由 | 暂缓 |
| [skynet-src/skynet_log.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_log.c) | `skynet-src/skynet_log.zig` | 6 | 记录服务消息 | 未开始 |
| [skynet-src/skynet_main.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_main.c) | `skynet-src/skynet_main.zig` | 2 | 可执行入口；配置的扩展在 6 | 未开始 |
| [skynet-src/skynet_module.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_module.c) | `skynet-src/skynet_module.zig` | 2 / 6 | 静态系统模块登记先行；动态装载待评估 | 未开始 |
| [skynet-src/skynet_monitor.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_monitor.c) | `skynet-src/skynet_monitor.zig` | 6 | 观察 worker 进展 | 未开始 |
| [skynet-src/skynet_mq.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_mq.c) | `skynet-src/skynet_mq.zig` | 1 | 服务邮箱、就绪队列 | 未开始 |
| [skynet-src/skynet_server.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_server.c) | `skynet-src/skynet_server.zig` | 1–4 | 上下文、消息发送、分发与退出 | 未开始 |
| [skynet-src/skynet_socket.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_socket.c) | `skynet-src/skynet_socket.zig` | 5 | socket 事件转换为服务消息 | 未开始 |
| [skynet-src/skynet_start.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_start.c) | `skynet-src/skynet_start.zig` | 2–3 | 启动、worker 唤醒与退出；后续接时钟、I/O | 未开始 |
| [skynet-src/skynet_timer.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_timer.c) | `skynet-src/skynet_timer.zig` | 4 | 根据时钟把到期事件投递给服务 | 未开始 |
| [skynet-src/socket_server.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/socket_server.c) | `skynet-src/socket_server.zig` | 5 | fd、事件轮询、连接与缓冲生命周期 | 未开始 |

## 头文件去向

以下是规划，不表示已有 Zig 文件。只含声明的头文件按职责归入 Zig 模块；含独立逻辑的头文件保留映射或注明替代。

| 上游头文件 | 计划去向 |
| --- | --- |
| [service-src/databuffer.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/service-src/databuffer.h) | 保留独立边界时对应 `service-src/databuffer.zig` |
| [service-src/hashid.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/service-src/hashid.h) | 保留独立边界时对应 `service-src/hashid.zig` |
| [skynet-src/atomic.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/atomic.h) | 标准库原子操作；记录替代 |
| [skynet-src/malloc_hook.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/malloc_hook.h) | 归入 `skynet-src/malloc_hook.zig` |
| [skynet-src/mem_info.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/mem_info.h) | 归入 `skynet-src/mem_info.zig` |
| [skynet-src/rwlock.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/rwlock.h) | 标准库同步原语或独立 Zig 实现，取决于并发需求 |
| [skynet-src/skynet.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet.h) | 核心类型归入对应模块；公共表面按实际 Zig API 确定 |
| [skynet-src/skynet_daemon.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_daemon.h) | 归入 `skynet-src/skynet_daemon.zig` |
| [skynet-src/skynet_env.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_env.h) | 归入 `skynet-src/skynet_env.zig` |
| [skynet-src/skynet_handle.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_handle.h) | 归入 `skynet-src/skynet_handle.zig` |
| [skynet-src/skynet_harbor.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_harbor.h) | 归入 `skynet-src/skynet_harbor.zig` |
| [skynet-src/skynet_imp.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_imp.h) | 启动类型与内部组合边界 |
| [skynet-src/skynet_log.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_log.h) | 归入 `skynet-src/skynet_log.zig` |
| [skynet-src/skynet_malloc.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_malloc.h) | Zig Allocator；需要额外统计时另评估 |
| [skynet-src/skynet_module.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_module.h) | 归入 `skynet-src/skynet_module.zig` |
| [skynet-src/skynet_monitor.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_monitor.h) | 归入 `skynet-src/skynet_monitor.zig` |
| [skynet-src/skynet_mq.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_mq.h) | 归入 `skynet-src/skynet_mq.zig` |
| [skynet-src/skynet_server.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_server.h) | 归入 `skynet-src/skynet_server.zig` |
| [skynet-src/skynet_socket.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_socket.h) | 归入 `skynet-src/skynet_socket.zig` |
| [skynet-src/skynet_timer.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_timer.h) | 归入 `skynet-src/skynet_timer.zig` |
| [skynet-src/socket_buffer.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/socket_buffer.h) | 保留独立边界时对应 `skynet-src/socket_buffer.zig` |
| [skynet-src/socket_epoll.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/socket_epoll.h) | 保留独立边界时对应 `skynet-src/socket_epoll.zig` |
| [skynet-src/socket_info.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/socket_info.h) | 保留独立边界时对应 `skynet-src/socket_info.zig` |
| [skynet-src/socket_kqueue.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/socket_kqueue.h) | 保留独立边界时对应 `skynet-src/socket_kqueue.zig` |
| [skynet-src/socket_poll.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/socket_poll.h) | 保留独立边界时对应 `skynet-src/socket_poll.zig` |
| [skynet-src/socket_server.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/socket_server.h) | 归入 `skynet-src/socket_server.zig` |
| [skynet-src/spinlock.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/spinlock.h) | 基于实测决定保留独立模块或用标准库同步原语 |
