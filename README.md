# skynet-zig

这是我用来学习 Skynet 的项目，定位是学习实验，**不适合生产使用**。我让 AI 从零用 Zig 写 Skynet 内核，沿着原版的目录、文件名和职责逐步实现，再用原版 Lua 库、服务和测试核对行为。想看它怎么拆任务、写代码、补测试和改审查意见，可以翻 [Pull Requests](https://github.com/roowe/skynet-zig/pulls?q=is%3Apr)。

## 为什么用 Zig

对我来说，C 源码还是难读。哈希表、链表这些轮子经常得自己写，读业务逻辑时还要跟着读一遍容器。用惯了高级语言，再回到这种写法就有点回不去了。

Zig 对我来说处在一个舒服的中间位置。它没有 C++ 那么多语言机制，也比 C 多了趁手的标准库容器。内存和数据布局依然看得见。我没有选 Rust，是因为所有权和借用会改变组织代码的方式，逐个模块跟 C 原版对照就没那么直接。这版还谈不上一比一复刻，但服务上下文、邮箱、就绪队列这些数据结构和职责都能对上，读起来还有 C 的味道。

## 做到哪儿

这个项目先停在单节点。已经能读原版 Lua 配置，启动 C 或 Lua 服务，通过原版 launcher 派生子服务，按本地名称调用，收定时响应，并用原版 `skynet.socket` 做 TCP 收发。多节点这次先不做。对我而言，把单节点从启动到消息分发、定时和网络的链路看明白，学习目的就达到了。官方 `examples/config` 还差 `harbor` 和 `debug_console` 所需的 `skynet.memory`，其余兼容差距见[单节点小结](docs/2026-12-02-single-node.md)。

这次读下来，我觉得 Skynet 写得很紧凑，代价是有些部分不好单独拆。比如 TCP 收到数据后，Skynet 把它包装成 `PTYPE_SOCKET`，直接投进对应服务的邮箱，和普通消息一起分发。若把网络层做成独立组件，我更习惯由应用层决定收到数据后怎么交给业务。Skynet 选了统一的服务消息入口，这是工程取舍。对这个学习项目来说，能跑通，能顺着代码把链路看明白，就够了。

## 构建与阅读

使用 Zig 0.17.1。首次构建会获取固定基线的 Lua 和 LPeg 源码。测试包含 C 插件和 Lua 服务的本地运行场景。

```sh
zig build
zig build test
```

用 `./zig-out/bin/skynet <config-file>` 读取 Lua 配置，或用 `./zig-out/bin/skynet <module> <library-path> [parameter]` 直接启动 C 插件。

- [开发计划](docs/development-plan.md)记录各阶段的实现顺序和原定验收范围。
- [迁移清单](docs/migration-map.md)记录上游基线、逐文件进度和测试证据。
- [AGENTS.md](AGENTS.md)记录文件映射规则和项目工作约定。
