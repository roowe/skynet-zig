# skynet-zig

从零用 Zig 重写 Skynet 内核。沿用上游源码的目录、文件名和职责，按行为验证迁移进度。首个目标是在单进程内让两个 Zig 测试服务通过邮箱收发消息并干净退出。

当前只有项目计划和开发约定，尚未实现运行时。

- [开发计划](docs/development-plan.md)：先迁什么、依赖什么、如何验收。
- [文件迁移清单](docs/migration-map.md)：上游基线与逐文件进度。
- [AGENTS.md](AGENTS.md)：一比一规则与 AEW 入口。
