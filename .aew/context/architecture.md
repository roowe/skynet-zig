# 架构

Main 读取 Lua 启动配置或显式的启动模块和库路径。配置模式按 `cpath` 查找 `bootstrap` 模块。Start 初始化单节点 Server，启动 C 服务、worker 和 socket 线程。关闭时，Start 推进定时器，等定时器、socket、就绪队列和在途工作清空，唤醒并等待线程退出，然后释放服务实例与动态库。

Server 用同一把锁保护 handle 表、邮箱状态、就绪队列和 Skynet 环境。`GETENV` 返回借用的 C 字符串，`SETENV` 只添加新键，环境在所有服务释放后销毁。worker 在锁内取得邮箱的独占分发回合，在锁外执行回调。投递可以追加到正在分发的邮箱，邮箱在回合完成前不会重新进入就绪队列。注销在锁内取消 handle 的可见性，持有回合的 worker 等回调返回后再释放上下文和待处理消息。

空闲 worker 在条件变量上等待新就绪邮箱，停止请求唤醒全部 worker。Zig 回调借用 payload。C 调用可转移 libc 分配的 payload，C 回调也可接管收到的 payload。

定时器以单调时钟推进，每 tick 为 10 毫秒。到期事件沿普通消息路径投递，成功入队后移除。注销在同一把调度锁内移除该服务尚未投递的定时器。

socket 线程在调度锁外等待 epoll 或 kqueue，在锁内处理非阻塞 I/O 和投递。socket 由服务持有，注销时同时关闭 fd 和释放积压写缓冲。已投递的 C 数据回调接管数据缓冲，未投递的缓冲由宿主释放。

[里程碑与验收](../../docs/development-plan.md)区分单线程基线与多 worker 的新增约束。
