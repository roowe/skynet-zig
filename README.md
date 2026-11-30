# skynet-zig

从零用 Zig 重写 Skynet 内核，保留原版 Lua 应用与 C service 的兼容性。内核沿用上游目录、文件名和职责；上层源码原样保留，用于兼容验收。

Zig 宿主可以加载一个 C 启动服务，默认用两个 worker 分发消息。不同服务可以并行，同一服务按 FIFO 执行回调。C 服务可以安排超时响应，也可以监听和连接 TCP 数字地址并接收 socket 事件。Linux 使用 epoll，macOS 使用 kqueue。当前支持的 C 接口和后续迁移范围见[迁移清单](docs/migration-map.md)。

用 Zig 0.17.1 构建宿主和运行测试。

```sh
zig build
zig build test
```

用 `./zig-out/bin/skynet <module> <library-path> [parameter]` 启动已编译的 C 服务。运行时测试会用固定基线的原版头文件构建并加载 C 测试插件。

- [开发计划](docs/development-plan.md)：先迁什么、依赖什么、如何验收。
- [文件迁移清单](docs/migration-map.md)：上游基线、逐文件进度与原版源码来源。
- [AGENTS.md](AGENTS.md)：一比一规则与 AEW 入口。
