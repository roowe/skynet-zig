# 架构

Main 读取启动模块和库路径，Start 加载 C 模块、初始化单节点 Server 并启动 worker。关闭时，Start 等就绪队列和在途工作清空，唤醒并 join 所有 worker，然后释放服务实例与动态库。

Server 用同一把锁保护 handle 表、邮箱状态和就绪队列。worker 在锁内取得邮箱的独占分发回合，在锁外执行回调。投递可以追加到正在分发的邮箱，邮箱在回合完成前不会重新进入就绪队列。注销在锁内取消 handle 的可见性，持有回合的 worker 等回调返回后再释放上下文和待处理消息。

空闲 worker 在条件变量上等待新就绪邮箱，停止请求唤醒全部 worker。Zig 回调借用 payload。C 调用可转移 libc 分配的 payload，C 回调也可接管收到的 payload。定时器和 socket 在后续阶段把事件转成同一条消息路径。

[里程碑与验收](../../docs/development-plan.md)区分单线程基线与多 worker 的新增约束。
