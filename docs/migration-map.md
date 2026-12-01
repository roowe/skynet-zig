# 文件迁移清单

基线：cloudwu/skynet 默认分支 `master` 在 2026-11-28 核验的 HEAD，[a2c00da](https://github.com/cloudwu/skynet/commit/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f)。此后固定到该提交，不随 `master` 漂移。

一比一清单记录该提交的 `skynet-src/` 和 `service-src/`（21 个 C 实现、27 个头文件）。`service-src/` 中原版 C 源码保留作宿主兼容对照；它们与后续 Zig 文件并存。实现阶段见[开发计划](development-plan.md)。

## 原样保留的上层源码

以下目录均从同一基线按原路径导入，保留[上游许可](../LICENSE.upstream-skynet)。导入不等于已经能在 Zig 内核运行。

| 目录 | 用途 |
| --- | --- |
| `lualib/` | Lua 应用库和运行时接口 |
| `lualib-src/` | 原版 Lua C 扩展 |
| `service/` | 原版 Lua 系统服务 |
| `service-src/` | 原版 C 服务；可作为 ABI 与动态装载的对照 |
| `examples/` | 原版示例应用、客户端与启动配置 |

宿主构建从固定基线获取 [Lua 5.5.1](https://github.com/cloudwu/skynet/tree/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/3rd/lua)，编译 Lua 库及其引用的 `atomic.h`、`spinlock.h` 内联代码。运行时内核全部由 Zig 实现。Lua 和 Skynet 的许可随构建产物安装。[Lua 许可](../LICENSE.upstream-lua) · [Skynet 许可](../LICENSE.upstream-skynet)

宿主编译原样保留的 [`lua-skynet.c`](../lualib-src/lua-skynet.c) 和 [`lua-seri.c`](../lualib-src/lua-seri.c)，在服务 VM 的 `package.preload` 注册 `skynet.core`。`skynet_error` 的 C 变参由独立的格式化桥接收，Linux arm64 上 Zig 0.17.1 的 LLVM 后端不支持此变参入口。

宿主也编译固定基线的 [LPeg](https://github.com/cloudwu/skynet/tree/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/3rd/lpeg) 和仓内的 [sproto](../lualib-src/sproto)，在每个服务 VM 的 `package.preload` 注册 `lpeg` 和 `sproto.core`。原版构建把它们安装为动态模块。这里的所有 VM 共用宿主内的一份 sproto 协议槽位，其他动态扩展仍通过 `lua_cpath` 加载。两项许可随宿主安装。[LPeg 许可来源](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/3rd/lpeg/lpeg.html#L1388-L1421) · [sproto 许可来源](https://github.com/cloudwu/sproto/blob/496dda836edcd16a8e0d5e5a8cbbe6a35a0741c8/LICENSE)

槽位读写由调用方协调。示例在协议服务初始化时写入，等初始化完成后再读取。覆盖已写槽位时，上游实现保留旧协议对象。

C 插件测试在 [`tests/upstream-skynet/`](../tests/upstream-skynet) 原样保留基线的 `skynet.h`、`skynet_malloc.h`、`skynet_socket.h`、`socket_buffer.h` 和 `socket_info.h`，适用上游许可。各文件来源见下方头文件表。

状态为 **未开始 / 部分 / 通过 / 暂缓**。只有该行约定范围已经实现且有测试证据才标「通过」。同一文件跨阶段实现时，注明已通过与剩余的行为；暂缓不计入已迁移。

## C 实现 → Zig 文件

| 上游文件 | Zig 目标 | 阶段 | 职责 | 状态 |
| --- | --- | --- | --- | --- |
| [service-src/service_gate.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/service-src/service_gate.c) | `service-src/service_gate.zig` | 7 | 网关；原版模块保留作兼容对照 | 未开始 |
| [service-src/service_harbor.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/service-src/service_harbor.c) | `service-src/service_harbor.zig` | 7 | 跨节点转发系统模块 | 未开始 |
| [service-src/service_logger.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/service-src/service_logger.c) | `service-src/service_logger.zig` | 6 | 系统 logger | 未开始 |
| [service-src/service_snlua.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/service-src/service_snlua.c) | [`service-src/service_snlua.zig`](../service-src/service_snlua.zig) | 6 | 内置 Lua 启动服务。在第一条邮箱消息中执行原版加载器及 preload，注册 `skynet.core`、`skynet.socketdriver`、`lpeg` 和 `sproto.core`。验证消息、定时响应、跨 VM 读取示例协议和 VM 释放。支持运行时派生服务，加载失败会通知本地 launcher。profile、信号和内存统计待接入。 | 部分 |
| [skynet-src/malloc_hook.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/malloc_hook.c) | `skynet-src/malloc_hook.zig` | 6 | 保留 C 插件依赖的分配与释放约定；内部实现方式待定 | 未开始 |
| [skynet-src/mem_info.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/mem_info.c) | `skynet-src/mem_info.zig` | 6 | 按服务统计内存 | 未开始 |
| [skynet-src/skynet_daemon.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_daemon.c) | `skynet-src/skynet_daemon.zig` | 6 | 守护进程与 PID 文件 | 未开始 |
| [skynet-src/skynet_env.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_env.c) | [`skynet-src/skynet_env.zig`](../skynet-src/skynet_env.zig) | 6 | 启动配置和服务添加的键存入只增不改的映射。C 字符串地址在扩容后仍有效。重复写入保留原值并返回失败。 | 通过 |
| [skynet-src/skynet_error.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_error.c) | [`skynet-src/skynet_error.zig`](../skynet-src/skynet_error.zig) | 6 | `skynet_error` 通过 [C 可变参数桥](../compat/skynet_error_varargs.c) 格式化消息，由 Zig 写入标准错误。日志服务投递待接入。 | 部分 |
| [skynet-src/skynet_handle.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_handle.c) | [`skynet-src/skynet_handle.zig`](../skynet-src/skynet_handle.zig) | 1 / 3 | 数字 handle 的登记、查询和注销由 Server 的调度锁串行化。保留高 8 位 harbor ID 和低 24 位本地 ID，用标准库哈希表存放借用指针。分发回合持有上下文至回调结束。支持本地名称和别名，在注销时一并移除。原版批量注销接口待接入。 | 部分 |
| [skynet-src/skynet_harbor.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_harbor.c) | `skynet-src/skynet_harbor.zig` | 7 | 远端服务路由 | 未开始 |
| [skynet-src/skynet_log.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_log.c) | `skynet-src/skynet_log.zig` | 6 | 记录服务消息 | 未开始 |
| [skynet-src/skynet_main.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_main.c) | [`skynet-src/skynet_main.zig`](../skynet-src/skynet_main.zig) | 2 / 6 | CLI 支持直接启动 C 模块和读取原版 Lua 配置，包含嵌套相对 `include`、`$NAME` 展开及标量配置。配置模式应用 `thread`、`harbor`、`cpath` 和 `bootstrap`，其余标量可由服务读取。日志服务和守护进程选项待接入。 | 部分 |
| [skynet-src/skynet_module.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_module.c) | [`skynet-src/skynet_module.zig`](../skynet-src/skynet_module.zig) | 2 / 6 | 按指定路径或 `cpath` 中的模板查找 C 模块，解析必需的 `_init` 和可选的 `_create`、`_release`。内置 `snlua` 复用相同的实例入口。按名缓存成功加载的动态库，所有服务释放后关闭。`_signal` 待接入。 | 部分 |
| [skynet-src/skynet_monitor.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_monitor.c) | `skynet-src/skynet_monitor.zig` | 6 | 观察 worker 进展 | 未开始 |
| [skynet-src/skynet_mq.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_mq.c) | [`skynet-src/skynet_mq.zig`](../skynet-src/skynet_mq.zig) | 1 / 3 | FIFO、回绕扩容和多 worker 邮箱交接已通过。Server 的调度锁保护就绪队列与邮箱状态。待接过载报告。 | 部分 |
| [skynet-src/skynet_server.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_server.c) | [`skynet-src/skynet_server.zig`](../skynet-src/skynet_server.zig) | 1–7 | 多 worker、在途上下文、定时器、本地 TCP 事件投递及 `GETENV`、`SETENV` 已通过。`LAUNCH` 可派生 C 和 Lua 服务。支持本地名称注册、查询和投递。注销会清除名称、取消定时器并关闭 socket。退出错误回包和跨节点路由待接入。 | 部分 |
| [skynet-src/skynet_socket.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_socket.c) | [`skynet-src/skynet_socket.zig`](../skynet-src/skynet_socket.zig) | 5 / 6 | C 与原版 Lua socket 库共用 `PTYPE_SOCKET`。listen 先报告绑定地址及实际端口，start 单独确认开始接收。已接入 TCP 控制、双优先级发送、描述符绑定与 netstat。UDP 和积压告警待迁移。 | 部分 |
| [skynet-src/skynet_start.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_start.c) | [`skynet-src/skynet_start.zig`](../skynet-src/skynet_start.zig) | 2–5 / 6 | 单节点可启动 C 或内置 Lua 服务、指定数量的 worker 和一个 socket 线程，由启动线程驱动单调时钟。Lua 加载失败会注销该服务。启动服务加载失败会返回节点启动错误，子服务加载失败由 launcher 告知请求方。关闭时通过管道唤醒 socket 线程并等待全部线程退出。日志服务和守护进程待接入。 | 部分 |
| [skynet-src/skynet_timer.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_timer.c) | [`skynet-src/skynet_timer.zig`](../skynet-src/skynet_timer.zig) | 4 / 6 | 单调时钟、10 毫秒 tick、近轮加四层和 32 位轮索引回绕已通过。正延迟按完整请求时长向上对齐，注销时取消待处理事件。启动时间与线程 CPU 计时留待日志、监控接入。 | 部分 |
| [skynet-src/socket_server.c](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/socket_server.c) | [`skynet-src/socket_server.zig`](../skynet-src/socket_server.zig) | 5 / 6 | TCP 数字地址监听与连接、分级续写、读暂停与恢复、跨服务接管、排空关闭及 fd 回收已通过。当前收到 EOF 时关闭连接。直接按域名连接、UDP、半关闭和积压告警待接入。 | 部分 |

Handle 验收在 macOS arm64、Zig 0.17.1 上运行 `ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-cache/global" zig build test --summary all`，以及加上 `-Doptimize=ReleaseSafe` 的同一命令。两种模式各通过 7 项测试。Handle 的 4 项覆盖注册与查询、注销后失效、扩容、编号回绕和分配失败后的重试。

Server 验收在同一平台和工具链上重新运行上述两种模式，各通过 12 项测试。新增的 5 项验证服务往返和 FIFO、成功投递后释放、拒绝已注销的目标、退出丢弃待处理消息、自注销与运行时关闭，以及服务创建和投递遇到分配失败时的清理。

阶段 2 在 macOS arm64、Zig 0.17.1 上使用相同两种模式运行 `zig build test`，各通过 12 项 Zig 单元测试和 5 个 C 动态加载场景。测试覆盖复制发送、`DONTCOPY` 原指针交付、回调接管 payload、实例释放、初始化失败、缺失 `_init`、可选入口和创建失败。

Linux arm64 的宿主、插件和测试程序交叉编译到 `aarch64-linux-gnu.2.35`，在 Ubuntu 22.04 容器中运行。Debug 和 ReleaseSafe 各通过同样的 12 项单元测试和 5 个动态加载场景。macOS 的 `leaks --atExit` 在成功交付和初始化失败两条路径均报告 0 个泄漏。

阶段 3 在 macOS arm64、Zig 0.17.1 上沿用上述 `zig build test` 命令，Debug 和 ReleaseSafe 各通过 15 项 Zig 测试和 5 个 C 插件场景。新增用例通过同步点验证不同服务并行、同一服务回调不重叠且保持 FIFO、注销后的在途 C 上下文，以及已等待的 worker 被唤醒并退出。

同样的两种构建在 Ubuntu 22.04 arm64 容器中各通过 15 项 Zig 测试和 5 个 C 插件场景，Zig 套件各重复 50 轮均通过。macOS 上用 `TSAN_OPTIONS=halt_on_error=1 zig test -lc -fsanitize-thread skynet-src/skynet_start.zig` 运行 15 项 Zig 测试，ThreadSanitizer 未报告数据竞争。

阶段 4 沿用 macOS arm64 的 Debug、ReleaseSafe 两条 `zig build test` 命令，分别通过 20 项 Zig 测试和 6 个 C 插件场景。可控时钟覆盖提前与重复投递、注销和 handle 复用、入队分配失败后重试、四层跨层及 32 位 tick 回绕。C 插件验证 `TIMEOUT` 和 `skynet_now` 的实际调用及响应消息。

同样的两种构建在 Ubuntu 22.04 arm64 上各通过 20 项 Zig 测试和 6 个 C 插件场景，定时器插件各重复 30 轮均通过。macOS 上用上述 ThreadSanitizer 命令运行了全部 20 项 Zig 测试，未报告数据竞争。

阶段 5 使用相同的 macOS arm64 Debug、ReleaseSafe 命令，各通过 24 项 Zig 测试和 7 个 C 插件场景。Ubuntu 22.04 arm64 运行 `aarch64-linux-gnu.2.35` 交叉构建产物，两种模式各通过同样的测试，socket 插件各重复 30 轮通过。两端的 TCP IPv4 回环用例验证监听和连接、实际短写、有序续写和分段读取、拒绝连接、优雅关闭、注销和 fd 回收。插件通过上游头文件验证邮箱收到连接、接受、数据和关闭事件。

macOS 的 ThreadSanitizer 在全部 24 项 Zig 测试与另行编译的宿主 socket 插件场景中均未报告数据竞争。`leaks --noContent --atExit` 检查宿主运行 socket 插件后的退出，报告 0 个内存泄漏。

阶段 5 审查补充了连接建立前的优雅关闭用例。连接成功后排空已接受的写入，再发出关闭事件。macOS arm64 上 Debug 和 ReleaseSafe 各通过 25 项 Zig 测试和 7 个 C 插件场景。

阶段 4 审查增加启动线程的重试用例。到期响应遇到邮箱扩容失败时保留定时器，worker 腾出空间后仅投递一次。macOS arm64 上 Debug 和 ReleaseSafe 各通过 21 项 Zig 测试和 6 个 C 插件场景，ThreadSanitizer 下 21 项 Zig 测试通过。

审查补充的 macOS 回归将初始化期间的一次 `DONTCOPY` 发送改为传入 `NULL` context 和显式来源 handle，同时验证初始化线程仍报告主线程 handle。

阶段 6 的启动配置在 macOS arm64 上用 Debug、ReleaseSafe 两种模式运行 `zig build test --summary all`，各通过 26 项 Zig 测试和 12 个宿主场景。Ubuntu 22.04 arm64 容器实际运行 `aarch64-linux-gnu.2.35` 的两种交叉构建产物，各通过同样的测试。配置场景验证嵌套 `include`、环境变量展开、`cpath` 回退、C 服务启动和回调、原样 `examples/config` 进入 `snlua` 查找，以及非法语法、类型和 worker 数量的报错。Zig 测试验证环境字符串在映射扩容后保持有效，macOS ThreadSanitizer 下 26 项通过。

阶段 6 的 Lua 启动服务在 macOS arm64 上用 Debug、ReleaseSafe 两种模式运行 `zig build test --summary all`，各通过 26 项 Zig 测试和 15 个宿主场景。Ubuntu 22.04 arm64 容器各运行同样的 `aarch64-linux-gnu.2.35` 测试。Lua 用例通过原版加载器和 `skynet` 库验证参数、preload、请求与回复、定时响应、退出，以及缺失 loader、服务脚本、依赖时的诊断和 VM 释放。macOS ThreadSanitizer 下的 26 项 Zig 运行时测试也通过。`leaks --noContent --atExit` 在正常退出和加载依赖失败的宿主上均报告 0 个泄漏。

Lua C 模块回归用固定基线头文件独立编译探针，再通过 `lua_cpath` 加载并调用宿主的 `luaL_checknumber`。macOS 宿主保留供动态模块解析的 Lua 和 Skynet API。

阶段 6 的本地服务创建与命名在 macOS arm64 的 Debug、ReleaseSafe 下运行 `zig build test --summary all`，各通过 27 项 Zig 测试和 16 个宿主场景。Ubuntu 22.04 arm64 容器运行两种模式的 `aarch64-linux-gnu.2.35` 产物，结果相同。四个 worker 通过原版 launcher 创建 Lua 子服务，验证跨 VM 请求和回复、别名随服务注销、同名复用、子服务加载失败回报，以及 C 服务初始化失败后的重试。Linux 新场景每种模式各重复 30 次通过。macOS ThreadSanitizer 下 27 项 Zig 测试通过，`leaks --noContent --atExit` 在多服务场景报告 0 个泄漏。

本地服务审查新增两个回归。启动 Lua 脚本派生监听服务后报错时，节点停止并释放子服务。另一次 `REG` 或 `NAME` 不会释放仍在注册的旧名称字符串，请求方最近一次命名结果在目标注销后仍可读取。

审查补充的配置回归使用 Lua 除法生成 `2.0` 和 `7.0`。启动按上游的十进制前缀规则读取 worker 数量和 harbor ID，C 服务的 `GETENV` 仍可读取原始字符串。

阶段 6 的 [sproto 用例](../tests/lua/protocols.lua)通过 launcher 启动原版 `examples/protoloader.lua`，再从另一个 VM 读取两个协议槽位。用例检查未初始化槽位的错误，验证 `get` 请求、带 session 的回复和 `heartbeat` 单向消息，三种报文均与固定基线的独立 Lua 解释器及动态模块逐字节一致。macOS arm64 和 Ubuntu 22.04 arm64 的 Debug、ReleaseSafe 均通过 28 项 Zig 测试和 18 个宿主场景。Linux 每种模式重复运行协议场景 30 次通过。

阶段 6 的 [Lua TCP 用例](../tests/lua/tcp.lua)用原版 `skynet.socket` 监听临时端口。另一个服务接管连接，暂停并恢复读取，校验 256 KiB 二进制数据、低优先级回复、netstat 计数与关闭后的资源回收。C 探针同时检查监听地址、端口与随后独立的 `start` 事件。macOS arm64 和 Ubuntu 22.04 arm64 在 Debug、ReleaseSafe 下各通过 29 项 Zig 测试和 19 个宿主场景，Linux 每种模式重复运行 Lua TCP 场景 30 次。固定基线的 `test/testsocket.lua` 在 macOS 的原版 C 宿主和 Zig 宿主上均返回相同问候语，并逐字节回显 20,000 字节。

[Lua socket 绑定](../compat/lua_socketdriver.c)复用基线 `lua-socket.c` 的缓冲和解包函数。TCP 地址入口校验完整地址和端口，解包前检查参数类型和消息长度。服务可用 `socket.resolve` 单独解析主机名，`open` 和 `listen` 接受数字地址。连接完成时如果无法获取对端地址，向所属服务投递该 socket 的错误事件。`netstat` 的读写时间与 `skynet.now()` 同源。绑定已有流式 socket 支持读写，绑定管道供 `socket.stdin` 等输入场景读取，关闭时保留调用方的原描述符。UDP 操作返回 Lua 错误。

Lua TCP 审查补充了地址和解包参数校验、连接错误投递及 `netstat` 时间的回归。macOS arm64 和 Ubuntu 22.04 arm64 容器均原生构建并运行完整套件，Debug 和 ReleaseSafe 均通过。macOS 的 Zig 套件也通过 ThreadSanitizer 检查。

## 头文件去向

下表记录当前实现和后续映射。只含声明的头文件按职责归入 Zig 模块，含独立逻辑的头文件保留映射或注明替代。

| 上游头文件 | 计划去向 |
| --- | --- |
| [service-src/databuffer.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/service-src/databuffer.h) | 保留独立边界时对应 `service-src/databuffer.zig` |
| [service-src/hashid.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/service-src/hashid.h) | 保留独立边界时对应 `service-src/hashid.zig` |
| [skynet-src/atomic.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/atomic.h) | Zig 内核使用标准库原子操作。基线 Lua 构建沿用此头文件。 |
| [skynet-src/malloc_hook.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/malloc_hook.h) | 归入 `skynet-src/malloc_hook.zig` |
| [skynet-src/mem_info.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/mem_info.h) | 归入 `skynet-src/mem_info.zig` |
| [skynet-src/rwlock.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/rwlock.h) | Handle 并发由 Server 的 `std.Io.Mutex` 协调 |
| [skynet-src/skynet.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet.h) | 已导出 `skynet_send`、`skynet_sendname` 和 `skynet_queryname`（`:handle`、`.name`）、`skynet_isremote`、`skynet_error`、`skynet_callback`、`skynet_current_handle`、服务入口中可用的 `skynet_now`，以及 `skynet_command` 的 `REG`、`NAME`、`QUERY`、`LAUNCH`、`EXIT`、`TIMEOUT`、`GETENV` 和 `SETENV` 分支。其余公开宿主接口随对应职责迁移。 |
| [skynet-src/skynet_daemon.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_daemon.h) | 归入 `skynet-src/skynet_daemon.zig` |
| [skynet-src/skynet_env.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_env.h) | 归入 [`skynet-src/skynet_env.zig`](../skynet-src/skynet_env.zig) |
| [skynet-src/skynet_handle.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_handle.h) | 归入 `skynet-src/skynet_handle.zig` |
| [skynet-src/skynet_harbor.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_harbor.h) | 归入 `skynet-src/skynet_harbor.zig` |
| [skynet-src/skynet_imp.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_imp.h) | 启动类型与内部组合边界 |
| [skynet-src/skynet_log.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_log.h) | 归入 `skynet-src/skynet_log.zig` |
| [skynet-src/skynet_malloc.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_malloc.h) | Zig 内部使用 Allocator，C 消息沿用基线头文件的 libc 分配与释放约定。内存统计在阶段 6 接入。 |
| [skynet-src/skynet_module.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_module.h) | 归入 `skynet-src/skynet_module.zig` |
| [skynet-src/skynet_monitor.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_monitor.h) | 归入 `skynet-src/skynet_monitor.zig` |
| [skynet-src/skynet_mq.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_mq.h) | 归入 `skynet-src/skynet_mq.zig` |
| [skynet-src/skynet_server.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_server.h) | 归入 `skynet-src/skynet_server.zig` |
| [skynet-src/skynet_socket.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_socket.h) | 归入 `skynet-src/skynet_socket.zig` |
| [skynet-src/skynet_timer.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/skynet_timer.h) | 归入 `skynet-src/skynet_timer.zig` |
| [skynet-src/socket_buffer.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/socket_buffer.h) | C 布局归入 [`skynet-src/skynet_socket.zig`](../skynet-src/skynet_socket.zig)，内部写缓冲由 `socket_server.zig` 持有 |
| [skynet-src/socket_epoll.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/socket_epoll.h) | [`skynet-src/socket_epoll.zig`](../skynet-src/socket_epoll.zig) 提供 Linux 电平触发事件 |
| [skynet-src/socket_info.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/socket_info.h) | [`skynet-src/socket_info.zig`](../skynet-src/socket_info.zig) 定义快照布局和释放入口 |
| [skynet-src/socket_kqueue.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/socket_kqueue.h) | [`skynet-src/socket_kqueue.zig`](../skynet-src/socket_kqueue.zig) 提供 macOS 电平触发事件 |
| [skynet-src/socket_poll.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/socket_poll.h) | [`skynet-src/socket_poll.zig`](../skynet-src/socket_poll.zig) 统一就绪事件与后端选择 |
| [skynet-src/socket_server.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/socket_server.h) | 归入 `skynet-src/socket_server.zig` |
| [skynet-src/spinlock.h](https://github.com/cloudwu/skynet/blob/a2c00da0ac206cbcc11793fd0e8fd7ea459aa70f/skynet-src/spinlock.h) | Zig 内核按职责选择标准库同步原语。基线 Lua 构建沿用此头文件。 |
