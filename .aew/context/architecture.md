# 架构

单线程 Server 已接通 MQ 和数字 handle 表，由 Zig 测试服务驱动。目标是一套独立 Zig 内核，原版 Skynet 内核只作为行为与文件参照。

Server 按 handle 查目标，将 payload 副本放入服务邮箱，再从就绪队列取邮箱执行回调。回调借用 payload 至返回。服务退出时，Server 先注销 handle，再在调度或关闭时释放待处理消息。定时器和 socket 在后续阶段把事件转成同一条消息路径。

[里程碑与验收](../../docs/development-plan.md)区分单线程基线与多 worker 的新增约束。
