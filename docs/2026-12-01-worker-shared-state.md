# 多 worker 的共享数据与锁

2026-12-01 源码对照。当前 Zig 实现 [`a164e11`](https://github.com/roowe/skynet-zig/tree/a164e1152d1b4fa6b8e75151bf2b5fc052ef856c/skynet-src) 把调度数据集中在 `Server`，用一把 `Io.Mutex` 协调。C 宿主对照取本地 `skynet` 的 [`0d842dd`](https://github.com/roowe/skynet/tree/0d842ddc1aeda00dd0318e1cb6963616a4dbe664/skynet-src)，按 handle 表、邮箱、就绪队列等资源分锁。该 checkout 含可选的 Zig 时间轮，正式迁移基线见[迁移清单](migration-map.md)。

| 共享资源 | C 宿主 | 当前 Zig 宿主 |
| --- | --- | --- |
| Handle 表 | 全局 `H`。使用读写保护，已注册的线程可走独立读者槽。查找时在读保护内增加 `context` 引用。 [C `skynet_handle.c`](https://github.com/roowe/skynet/blob/0d842ddc1aeda00dd0318e1cb6963616a4dbe664/skynet-src/skynet_handle.c#L195) | 每个 `Server` 一张哈希表。查目标、复制 payload 与入队在同一把 `Server.mutex` 下完成。 [Zig `send`](https://github.com/roowe/skynet-zig/blob/a164e1152d1b4fa6b8e75151bf2b5fc052ef856c/skynet-src/skynet_server.zig#L184) |
| 服务邮箱与就绪队列 | 每个邮箱与全局就绪队列分别有锁。发送线程持有邮箱锁，发布空闲邮箱时再拿全局队列锁。worker 取走邮箱后释放全局队列锁，再查 handle 和取消息。 [C `skynet_mq_push`](https://github.com/roowe/skynet/blob/0d842ddc1aeda00dd0318e1cb6963616a4dbe664/skynet-src/skynet_mq.c#L190) · [C 分发](https://github.com/roowe/skynet/blob/0d842ddc1aeda00dd0318e1cb6963616a4dbe664/skynet-src/skynet_server.c#L293) | `Server.mutex` 同时保护所有邮箱和就绪队列。不同邮箱的入队以及各 worker 的取消息操作共享这个临界区。 [Zig 锁覆盖范围](https://github.com/roowe/skynet-zig/blob/a164e1152d1b4fa6b8e75151bf2b5fc052ef856c/skynet-src/skynet_server.zig#L60) |
| `Context` 生命周期 | 注销摘除 handle，已取到的引用继续有效。最后一次减引用时释放实例并标记邮箱待回收。 [C 注销](https://github.com/roowe/skynet/blob/0d842ddc1aeda00dd0318e1cb6963616a4dbe664/skynet-src/skynet_handle.c#L132) · [C 引用释放](https://github.com/roowe/skynet/blob/0d842ddc1aeda00dd0318e1cb6963616a4dbe664/skynet-src/skynet_server.c#L205) | 注销在锁内摘 handle 并标记 `retired`，同时取消定时器、关闭服务的 socket。若邮箱正在分发，持有邮箱的 worker 在回调结束后回收 `Context`。 [Zig 注销](https://github.com/roowe/skynet-zig/blob/a164e1152d1b4fa6b8e75151bf2b5fc052ef856c/skynet-src/skynet_server.zig#L254) · [Zig 分发](https://github.com/roowe/skynet-zig/blob/a164e1152d1b4fa6b8e75151bf2b5fc052ef856c/skynet-src/skynet_server.zig#L434) |
| 分发权与轮次 | `in_global = 1` 涵盖已排队和 worker 持有。worker 可按权重跑一批，无其他就绪邮箱时可继续持有当前邮箱。 [C 分发](https://github.com/roowe/skynet/blob/0d842ddc1aeda00dd0318e1cb6963616a4dbe664/skynet-src/skynet_server.c#L309) | `queued` 与 `dispatching` 是不同状态。worker 每轮一条，回调结束后根据邮箱是否还有消息决定转空闲或回队尾。 [Zig `finishTurn`](https://github.com/roowe/skynet-zig/blob/a164e1152d1b4fa6b8e75151bf2b5fc052ef856c/skynet-src/skynet_mq.zig#L109) |
| 唤醒、定时与 socket | worker 等独立的 `pthread` 条件变量，timer 和 socket 按休眠人数尝试唤醒。时间轮有独立锁，socket 用控制管道及每连接的发送锁。 [C 唤醒](https://github.com/roowe/skynet/blob/0d842ddc1aeda00dd0318e1cb6963616a4dbe664/skynet-src/skynet_start.c#L55) · [C 时间轮](https://github.com/roowe/skynet/blob/0d842ddc1aeda00dd0318e1cb6963616a4dbe664/skynet-src/skynet_timer.c#L181) · [C socket](https://github.com/roowe/skynet/blob/0d842ddc1aeda00dd0318e1cb6963616a4dbe664/skynet-src/socket_server.c#L1823) | 新就绪邮箱直接 `signal`。定时器推进、socket 状态处理和投递共享调度锁，socket 的阻塞轮询在锁外。 [Zig 定时](https://github.com/roowe/skynet-zig/blob/a164e1152d1b4fa6b8e75151bf2b5fc052ef856c/skynet-src/skynet_server.zig#L224) · [Zig socket](https://github.com/roowe/skynet-zig/blob/a164e1152d1b4fa6b8e75151bf2b5fc052ef856c/skynet-src/skynet_server.zig#L287) · [Zig 唤醒](https://github.com/roowe/skynet-zig/blob/a164e1152d1b4fa6b8e75151bf2b5fc052ef856c/skynet-src/skynet_server.zig#L429) |

两边都在调度锁之外执行回调。跨服务可并行，同一服务由当前 worker 独占分发。Zig 的并发用例覆盖两 worker 并行、同邮箱 FIFO 与回调不重叠。 [Zig 并发用例](https://github.com/roowe/skynet-zig/blob/a164e1152d1b4fa6b8e75151bf2b5fc052ef856c/skynet-src/skynet_start.zig#L60)

## 待做实验

同等负载下，两套调度的吞吐与尾延迟差多少？Zig 的调度锁等待主要发生在哪些操作？本次只做源码对照，实验待跑。

| 场景 | 对照点 |
| --- | --- |
| 短回调，持续发送本地消息 | 分别投递到单个热点邮箱和均匀分布的多邮箱。先匹配 1、2 个 worker，观察邮箱数和并发度变化后的吞吐、尾延迟与锁等待。 |
| 同样的消息流，增加固定回调工作量 | 观察锁外回调变重后，跨服务并行能带来多少吞吐，以及调度锁等待如何变化。 |
| 空闲后突发投递 | 等 worker 进入等待，再发送相同大小的消息批次。量首条消息从入队到回调开始的延迟，观察直接唤醒和周期唤醒的差异。 |
| 短消息加定时器与本地 TCP | 用相同的定时与 I/O 事件速率，比较纯消息负载与混合负载下的尾延迟、吞吐和锁等待。 |

- 同机、同 worker 数、可比的优化构建，统一消息大小、拷贝模式和回调逻辑。预热后重复采样，记录源码提交、构建命令、平台、负载和重复次数。做 1 worker 对照时在测试入口显式选择 worker 数。
- 采集每秒消息数、入队到回调开始的 p50 / p95 / p99，以及按操作分类的锁等待和持锁耗时。测吞吐与延迟时先关闭埋点，再单独启用锁计时定位竞争。
- 将 C ↔ Zig 结果记为整体调度差异，批量策略、分配器和唤醒方式也会影响结果。若要量化锁粒度本身的影响，再做同一 Zig 实现内的 A/B，只调整锁的划分，并复跑并发语义用例。
