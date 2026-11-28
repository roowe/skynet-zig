# 编码

- 起始工具链为 Zig 0.17.1。[构建入口](../../build.zig)提供宿主可执行文件、Zig 单元测试和 C 插件集成测试。
- 实现路径与职责遵循根 [AGENTS.md](../../AGENTS.md)。内核内部用 Zig 类型表达所有权；跨宿主 ABI 的类型布局、调用约定与内存释放遵循上游公开契约。
- Zig 内核不链接原 Skynet C 内核。阶段 1 的测试不依赖 Lua；[首版验收](../../docs/development-plan.md#首版验收)必须覆盖原版 Lua 应用和 C service。
