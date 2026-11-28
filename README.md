# skynet-zig

从零用 Zig 重写 Skynet 内核，保留原版 Lua 应用与 C service 的兼容性。内核沿用上游目录、文件名和职责；上层源码原样保留，用于兼容验收。

当前已带入原版上层源码，并实现单线程邮箱、就绪队列和数字 handle 表。服务运行时尚未接入。

用 Zig 0.17.1 运行单元测试：

```sh
zig build test
```

- [开发计划](docs/development-plan.md)：先迁什么、依赖什么、如何验收。
- [文件迁移清单](docs/migration-map.md)：上游基线、逐文件进度与原版源码来源。
- [AGENTS.md](AGENTS.md)：一比一规则与 AEW 入口。
