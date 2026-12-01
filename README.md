# skynet-zig

从零用 Zig 重写 Skynet 内核，保留原版 Lua 应用与 C service 的兼容性。内核沿用上游目录、文件名和职责；上层源码原样保留，用于兼容验收。

Zig 宿主可以加载一个 C 启动服务。不同服务可以并行，同一服务按 FIFO 执行回调。C 服务可以安排超时响应，也可以监听和连接 TCP 数字地址并接收 socket 事件。Linux 使用 epoll，macOS 使用 kqueue。当前支持的 C 接口和后续迁移范围见[迁移清单](docs/migration-map.md)。

用 Zig 0.17.1 构建宿主和运行测试。首次构建会从固定的 Skynet 基线获取 Lua 和 LPeg 源码。

```sh
zig build
zig build test
```

用 `./zig-out/bin/skynet <config-file>` 读取原版 Lua 启动配置。可按 `cpath` 启动 C 服务，也可用 `bootstrap = "snlua <service> [args]"` 通过原版加载器启动 Lua 服务。运行中的服务可通过 `skynet.launch` 创建子服务。将原版 launcher 注册为 `.launcher` 后，Lua 服务可通过 `skynet.newservice` 等待子服务初始化，并通过本地名称调用它。

Lua 服务内置 `lpeg` 和 `sproto.core`。原版 `examples/protoloader.lua` 在初始化时编译并保存示例协议。等 `skynet.newservice("protoloader")` 返回后，其他服务即可按槽位读取协议并编解码报文。

原版 `skynet.socket` 可以监听和连接 TCP 数字地址，将接受的连接交给另一个 Lua 服务，并暂停、恢复、读写和关闭连接。运行官方 `examples/config` 时，`cmaster` 和 `cslave` 已能在本地建立 TCP 连接。继续启动还需要 `harbor` 服务和 `debug_console` 依赖的 `skynet.memory`。

也可以用 `./zig-out/bin/skynet <module> <library-path> [parameter]` 直接启动已编译的 C 服务，此模式默认使用两个 worker。运行时测试会用固定基线的原版头文件构建并加载 C 测试插件。

- [开发计划](docs/development-plan.md)：先迁什么、依赖什么、如何验收。
- [文件迁移清单](docs/migration-map.md)：上游基线、逐文件进度与原版源码来源。
- [AGENTS.md](AGENTS.md)：一比一规则与 AEW 入口。
