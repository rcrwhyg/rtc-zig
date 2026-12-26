# AGENTS.md - rtc-zig project rules

## Mission

`rtc-zig` 是围绕《RTC程序设计：实时音视频权威指南》目录主题开展的 Zig
RTC 学习项目。外部仓库 <https://github.com/davidapp/rtcbook> 只有第 1-4 章的
随书工程，是可审计的行为参考但绝不内置到本仓库。第 5-10 章及所有未明确来自
外部源码的模块都属于项目原创教学实现，不冒充书籍实现。`doc/` 是项目知识库，
代码应保持 idiomatic Zig，而不是逐行翻译 C++。

书中的随书源码使用 MIT 许可证；书籍正文、插图和版式并未随该许可证授权。
不要复制书籍原文、图表或大段 C++ 内容，只写自己的摘要、引用与实现。

流媒体/RTC 的生产实现以 Rivulet 为强参考和首选提供方。`rtc-zig` 是学习实验
室，不维护第二套生产栈；职责矩阵、教学实现边界和依赖门槛见
`doc/architecture/rivulet.md`。依赖方向只能是 `rtc-zig -> rivulet-*`。

## Baseline facts

- 工具链基线：Zig **0.17.1**（2026-12-25 官方稳定版），见 `.zigversion`。
  改代码前运行 `zig version`；API 签名以本机 `lib/std` 为最终依据。
- `std.Io` 是阻塞 I/O、网络、文件、时间、同步和随机数的统一入口。不要使用
  旧版 `std.net`、`std.Thread.Mutex` 或托管式 `ArrayList` 写法。
- 当前没有外部 Zig 依赖，任何构建步骤都不得依赖网络。Rivulet 目前只作为强参考；
  其公开包满足 `doc/architecture/rivulet.md` 的门槛后，才允许用 `url + hash`
  锁定依赖，禁止提交 `../rivulet` 本地路径依赖。
- Windows 有 Media Foundation、WASAPI 与运行时 OpenH264 后端。macOS 已验证
  纯 Zig 模块和全部 406 个单元测试；Linux/Windows 原生测试和 Android/iOS
  编译检查由 GitHub Actions 覆盖。移动端当前是纯 Zig 核心编译验证，不是原生
  采集/渲染运行时。
- 参考源码统一通过 <https://github.com/davidapp/rtcbook> 获取，不复制进本项目；
  需要本地阅读时可把参考仓库单独克隆到 `../rtcbook`。
- `testdata/rtcbook/` 只保留两份经 MIT 合规核验的 BMP/AVI 课程样本，来源与哈希
  记录在同目录 README；不要把参考仓库其他文件复制进来。

## Context routing

所有任务先读 `doc/status.md` 和 `git status --short`。按任务加载最小必要上下文：

| 任务 | 必读 |
|------|------|
| AI 协作与上下文组织 | `doc/ai/collaboration.md` |
| Zig / 构建 / std.Io | 全局 `zig-0-17`（若可用）、`doc/zig/0.17-notes.md` |
| 流媒体/RTC 能力归属、Rivulet 复用与贡献 | `doc/architecture/rivulet.md` |
| 可选 GUI、可视化工作台或窗口/渲染后端 | `doc/architecture/gui.md`、`doc/roadmap.md` 的 `G0-G3` |
| C++ 模块移植 | 全局 `rtc-media-zig-porting`（若可用）、`doc/rtcbook/external-reference.md`、`doc/rtcbook/chapter-map.md`、`doc/rtcbook/reference-defects.md` |
| 书籍主题与原创设计 | `doc/rtcbook/evidence-policy.md`、`doc/rtcbook/overview.md`、`doc/rtcbook/chapter-map.md` |
| 新增或修改课程 | `.agents/skills/rtc-chapter/SKILL.md`、`doc/rtcbook/chapter-map.md` |
| 协议、线格式或 RFC | 全局 `rtc-protocol-engineering`（若可用）、`doc/rfc/README.md` |
| 学习路径与知识地图 | `doc/learning/README.md` |
| 阶段状态与后续方向 | `doc/status.md`、`doc/roadmap.md` |

仓库内只维护课程专属技能 `rtc-chapter`。其余全局技能是可选的通用加速层，
项目文档与本文件始终是公开仓库的正式依据，外部贡献者无需安装全局技能。

## Safety and change gates

- 删除、覆盖或移动关键文件，修改 Agent 全局配置、CI/CD、部署、认证、会话、
  加密、迁移或公共共享资产前，按用户提供的 Jev 规则做安全评估。
- 跨模块架构、多阶段重构或存在多个执行分支的任务，先用 Jev 做复杂度路由。
- Jev 返回 `allow` 且置信度不低于 `0.80` 才可执行高风险动作；其余结果停下
  说明，不得绕过。
- 当前不新增或升级外部 Zig 依赖。Rivulet 发布可复用包后，可作为流媒体/RTC
  首选依赖，但仍须先核对包边界、版本/hash、许可证、跨平台 CI 和离线获取方式，
  并更新 `doc/architecture/rivulet.md` 与 `doc/roadmap.md`；其他依赖仍须先说明。
- GUI 是可选独立宿主，不经 `G0-GUI-GATE` 不改变根 manifest、默认构建或 webview
  约束。不得把窗口、GPU 或 UI 框架类型带入 `src/rtc/`、`src/video/`、
  `src/audio/`、`src/common/`；CLI 与 GUI 必须共享类型化模型，禁止解析 CLI 文本。
- 不自动 commit、建分支、push 或创建 PR。用户明确要求时才做。

## Engineering rules

- 先定位再读取：优先 `rg`、符号检索和带行号局部阅读，避免整文件倾倒。
- 多文件改动先给简短计划；修改前读取调用方、接口和相邻测试。
- 显式传 `std.mem.Allocator`，用 `defer` / `errdefer` 管理所有权。
- 外部输入先检查长度；截断、超大长度和非法字段返回错误，不 panic。
- 不把 `unreachable` 用在文件、网络、用户输入或协议字节上。
- 平台后端必须实现同一接口契约；未支持平台返回明确错误，不能破坏编译。
- 模块级可变全局状态禁止使用，编译期常量表除外。
- `src/rtc/` 现有实现默认是 `teaching-only` 或 `upstream-candidate`，不是生产
  完整性承诺。新增或扩展前先读 `doc/architecture/rivulet.md`；生产级能力和长期
  维护责任交给 Rivulet，课程只保留有界教学内核及验证证据。
- 新公共 API 必须从 `src/root.zig` 导出，并在根测试块中引用。
- GUI 操作不得在 UI 线程阻塞网络/文件/解码；使用有界命令/事件、显式取消和
  可注入的时钟/输入/渲染后端。媒体帧按单所有者传递，纹理释放前确认 GPU 使用完毕。

## Protocol and porting rules

- 移植前从 GitHub 或独立的 `../rtcbook` 克隆读取 C++ 头文件和实现，记录到
  `doc/rtcbook/chapter-map.md`。
- C++ 有缺陷时，明确选择“兼容复现”或“修正并记录偏差”，写入
  `doc/rtcbook/reference-defects.md`。
- 协议改动先确认项目基线 RFC 和 RFC Editor 的现行状态。若基线已被替代，
  默认保持现有线格式，在 `doc/rfc/` 登记迁移方向，不静默升级语义。
- 测试必须覆盖精确字节布局、正常编解码、截断/非法输入和长度边界，不能只测
  round-trip。优先使用 RFC 官方向量或独立脚本复核。
- 测试不得依赖外部参考仓库；需要样本时合成最小字节，或放入 `testdata/` 并
  说明来源。

## Verification

默认完成门槛：

```sh
zig build verify
```

它会运行单元测试、`fmt-check`、课程清单和四个平台无关 CLI 冒烟课程；Windows
目标还会额外运行一帧 OpenH264 解码冒烟。
更细粒度的检查：

```sh
zig build test --summary all
zig build fmt-check
zig build run -- list
zig build -Dtarget=x86_64-windows
```

- 改 CLI：至少运行 `list` 和一个 `run`。
- 改协议：增加精确布局、截断、错误路径和独立向量测试。
- 改平台后端：至少验证当前主机，并尽量交叉编译另一个主要目标。
- 改 GUI：核心模型测试留在 headless；GUI 单独做逐目标编译和当前主机运行冒烟，
  不把编译成功写成运行时已验证，也不在默认 `zig build verify` 中加入窗口依赖。
- 本地 `verify` 只执行当前能运行的目标；Android/iOS 等非本机目标通过 CI
  编译检查，不要把它们加入本地运行门禁。
- 改文档或规则：验证所有路径、命令和状态声明仍可复现。
- 无法验证的内容必须明确写出，不能把静态计数当作测试通过。

## Documentation and handoff

- `doc/` 使用中文，保留英文标识符、RFC 名和 API 名。
- 对 C++ 行为的陈述必须给出来源路径；未验证内容标记为 **planned** 或
  **inferred**。
- 只有法律允许核对的具体书页/正文或目录条目才能作为书籍依据。目录只能证明
  主题位置，不能证明书中使用了某个算法或参数；没有正文依据时统一写“目录主题
  派生/项目原创”，禁止写“书中实现/按书中方案/原书算法”。
- 新增任何“书中说/书中使用”表述前，先在 `doc/rtcbook/evidence-policy.md`
  登记 `book-text` 证据；无法登记的内容删除或改为 `project-original`。
- 代码注释引用书籍主题时使用 `Provenance:` 标明 `toc-topic`、
  `reference-source`、`external-spec` 或 `project-original` 的组合。
- 新增协议、完成阶段或改变平台支持范围时，同步更新：
  `doc/status.md`、`doc/roadmap.md`、`doc/rtcbook/chapter-map.md` 和
  `doc/rfc/` 中相关条目。
- 改变模块能力归属、Rivulet 依赖方向或教学/生产边界时，同步更新
  `doc/architecture/rivulet.md`、课程技能、`doc/status.md` 和 `doc/roadmap.md`。
- 结束一个可恢复的任务边界前，记录当前状态、改动文件、真实验证命令与结果、
  未完成项和风险。不要把失败过程细节堆进长期文档。
- 保持 `doc/README.md` 为知识库总索引。

## Git

- 提交主题必须大写开头、命令式、英文、不超过 50 个字符、结尾不加句号。
- 提交必须聚焦；不要提交 `.zig-cache/`、`zig-out/` 或课程临时输出。
- 公开主线以 GitHub `origin/main` 为准；Codeup 仅保留为历史远端。不要为了
  同步参考实现而把 `davidapp/rtcbook` 的内容复制进本仓库。
- 不复制或 vendoring Rivulet 源码来模拟依赖；只使用已发布公开包经窄适配层集成。
