# 架构

Main 读取启动模块和库路径，Start 加载 C 模块、初始化单节点 Server 并驱动调度。关闭时，Server 先释放服务实例，Start 随后关闭动态库。

Server 按 handle 查目标，将消息放入服务邮箱，再从就绪队列取邮箱执行回调。Zig 回调借用 payload。C 调用可转移 libc 分配的 payload，C 回调也可接管收到的 payload。服务退出时，Server 先注销 handle，再在调度或关闭时释放待处理消息。定时器和 socket 在后续阶段把事件转成同一条消息路径。

[里程碑与验收](../../docs/development-plan.md)区分单线程基线与多 worker 的新增约束。
