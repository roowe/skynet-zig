# skynet-zig

## 文件一比一

- 以[迁移清单中的固定上游提交](docs/migration-map.md)为底稿。从零用 Zig 实现，不链接旧 Skynet C 内核。
- 需要重写的上游 `.c` 文件保留相同目录、主文件名和职责，只把扩展名改为 `.zig`。例如 `skynet-src/skynet_mq.c` → `skynet-src/skynet_mq.zig`。这是一对一文件映射，不要求逐行翻译或保留内部 C ABI。
- 声明型 `.h` 归入对应 Zig 模块；独立实现型头文件在清单中单独记录去向。标准库替代、暂缓或偏离原版行为都要在清单或对应 PR 说明。
- 同一 PR 更新受影响的映射与验收证据。仅建文件或只覆盖部分行为，不记为完成。

## 按任务读取

- **迁移或排期**：[开发计划](docs/development-plan.md)、[迁移清单](docs/migration-map.md)。
- **改运行时边界**：[架构](.aew/context/architecture.md)、[模块职责](.aew/context/modules.md)、[术语](.aew/context/glossary.md)。
- **写代码或验证**：[编码](.aew/standards/coding.md)、[测试](.aew/standards/testing.md)。
- **变更边界或发布内容**：[安全](.aew/standards/security.md)、[文档与来源](.aew/standards/documentation.md)。
- **任务规格、提 PR 或合入**：[AEW](.aew/workflow.md)、[Git](.aew/standards/git.md)；遇到重复问题查[经验](.aew/lessons/index.md)。
