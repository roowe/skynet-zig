# 版本小结 · 单节点 Lua 与 TCP

截至 2026-12-02，学习项目先停在**单节点**。已沿阶段 6 跑通本地 Lua 服务主链。系统模块、完整 ABI 和阶段 7 的跨节点兼容留作差距记录。

对照 Zig [`09011be`](https://github.com/roowe/skynet-zig/tree/09011be12099b7ac810b1da7f3e6915305ae92a2) 与本地 Skynet C 宿主 [`0d842dd`](https://github.com/roowe/skynet/tree/0d842ddc1aeda00dd0318e1cb6963616a4dbe664)。逐文件状态仍以[迁移清单的固定上游基线](migration-map.md)为准。

## 从上一版推进了什么

在[多 worker、定时与 TCP](2026-12-01-runtime-tcp.md)的基础上，接入了原版 Lua 配置和 `snlua`，包括配置 `include`、环境变量展开、`cpath` 和模块缓存。原版 launcher 可创建 Lua 子服务，子服务能按本地名称互调、等待定时响应和退出。原版 `examples/protoloader.lua` 可写入 sproto 协议槽，另一个 VM 可读取并编解码。原版 `skynet.socket` 可监听、连接、跨服务接管、暂停、恢复和读写 TCP，底层通过 `PTYPE_SOCKET` 把事件交给服务邮箱。

## 和原版的差距

| 范围 | 当前边界 |
| --- | --- |
| 官方示例 | 原样 `examples/config` 已进入启动链，`cmaster` 和 `cslave` 能建立本地 TCP 连接。完整启动仍卡在 `harbor` 和 `debug_console` 依赖的 `skynet.memory`，示例网关链路尚未验收。 |
| 系统与管理 | 完整 logger、服务消息日志、worker 监控、按服务内存统计、守护进程、模块 `_signal`、部分服务管理命令和退出错误回包待接。 |
| 网络与 C ABI | TCP 原版 Lua 接口已有本地用例。UDP、半关闭、积压告警、直接按域名连接等行为仍有差距，原版 C 服务和为原版构建的动态插件也尚未做完整 ABI 验收。 |
| 跨节点 | gate、harbor、cluster 和原版 C ↔ Zig 双向节点互通未完成。本地 sproto 报文已有逐字节对照。 |
| 调度实现 | Zig 由 `Server.mutex` 统一保护 handle、邮箱、就绪队列、时间轮和 socket 状态，回调在锁外运行。C 按资源分锁。吞吐、尾延迟与锁竞争的对照实验待跑。见[共享数据与锁](2026-12-01-worker-shared-state.md)。 |

按迁移清单的 21 个 C 实现文件计，1 个通过、11 个部分实现、9 个未开始。

## 已有验收

迁移清单记录了 macOS arm64 和 Ubuntu 22.04 arm64 的 Debug、ReleaseSafe 验收，Lua TCP 阶段各为 **29 项 Zig 测试、19 个宿主场景**。固定基线的 `test/testsocket.lua` 在 macOS 的 C 与 Zig 宿主上返回相同问候语，并逐字节回显 20,000 字节。原版 sproto 示例的请求、回复和单向报文也通过逐字节对照。 [验收记录](migration-map.md#c-实现--zig-文件)
