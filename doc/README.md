# 文档索引

本目录是 `rtc-zig` 的知识库。代码回答“怎么实现”，文档回答“为什么这样实现、参考了什么、还差什么”。

## 目录

| 文件 | 内容 |
|------|------|
| [`status.md`](status.md) | **当前断点**：最后一次停在哪、下一步做什么、换机器怎么接上 |
| [`setup.md`](setup.md) | 新电脑上手：环境、克隆布局、首次验证、Windows 限制、本仓库不包含的内容 |
| [`ai/collaboration.md`](ai/collaboration.md) | AI 上下文分层、技能路由、任务流程、验证矩阵和会话交接 |
| [`architecture/rivulet.md`](architecture/rivulet.md) | Rivulet 强参考/强依赖边界、模块归属、教学例外和发布门槛 |
| [`architecture/gui.md`](architecture/gui.md) | 可选 native GUI 的调研、候选对比、模型/依赖边界、G0-G3 里程碑和验证闸门 |
| [`learning/README.md`](learning/README.md) | 从环境、媒体基础到 RTC 协议栈的分阶段学习路线 |
| [`rfc/README.md`](rfc/README.md) | RFC/草案基线、现行标准、实现映射和迁移缺口 |
| [`rtcbook/overview.md`](rtcbook/overview.md) | 书籍元信息、完整目录、上游仓库结构、覆盖范围分析 |
| [`rtcbook/evidence-policy.md`](rtcbook/evidence-policy.md) | 书籍正文、目录、随书源码、公开规范与项目原创的证据分级和写作规则 |
| [`rtcbook/chapter-map.md`](rtcbook/chapter-map.md) | C++ 模块/章节 → Zig 模块的逐项映射与状态 |
| [`rtcbook/external-reference.md`](rtcbook/external-reference.md) | 外部 GitHub 参考仓库、逻辑路径映射、许可和取样方式 |
| [`rtcbook/hello-protocol.md`](rtcbook/hello-protocol.md) | HelloRTC 线协议、分帧、字节序陷阱、消息流 |
| [`zig/0.17-notes.md`](zig/0.17-notes.md) | Zig 0.17 的关键变化：`main(Init)`、`std.Io`、容器、网络、文件、时间、线程 |
| [`zig/build-and-test.md`](zig/build-and-test.md) | 本项目的构建系统、测试、格式化、交叉编译 |
| [`zig/cpp-to-zig.md`](zig/cpp-to-zig.md) | C++ 习惯到 Zig 惯用法的对照表与示例 |
| [`rtc/foundations.md`](rtc/foundations.md) | 第 1 章：比特、字节序、编码、Socket 与线程模型 |
| [`rtc/video.md`](rtc/video.md) | 第 2-3 章：像素、YUV/I420、采集、渲染、时间戳 |
| [`rtc/audio.md`](rtc/audio.md) | 第 4-5 章：PCM、WAV、采集、渲染、AEC/AGC/ANS/VAD |
| [`rtc/advanced.md`](rtc/advanced.md) | 第 6-10 章：编解码、信令、传输优化、架构、指标；末尾有第 6-10 章练习 |
| [`roadmap.md`](roadmap.md) | 当前能力矩阵、完成度定义、后续里程碑、验收标准和风险 |

## 写作约定

- 各领域文档末尾的“练习与验收”按目录第 1-10 章主题组织：
  `foundations.md`（第 1 章）、`video.md`（第 2-3 章）、`audio.md`（第 4-5 章）、
  `advanced.md` 第 8 节（第 6-10 章）。目录列出附录 A 为习题答案，但随书源码
  仓库不含正文；这里的练习均为项目原创，不声称是书中题目或答案。

- 知识文档使用中文；代码标识符、类型名、命令行保持英文。
- 引用 C++ 行为时写出源文件路径，例如 `Common/Net/DTCPServer.cpp`。
- 所有书籍相关表述遵守 [`rtcbook/evidence-policy.md`](rtcbook/evidence-policy.md)：
  目录只证明主题，随书源码只证明代码行为；没有正文登记时写“项目原创/目录主题派生”。
- 当前工具链为 Zig 0.17.1；已验证的 API 标注验证平台/版本，推测或未实现的内容标注 **planned**。
- 不在文档中复制书籍原文、图表或大段 C++ 代码，只做摘要与链接。

## 事实来源

1. 外部 GitHub 仓库 <https://github.com/davidapp/rtcbook>（行为基准，不内置）。
2. 本机 Zig 0.17.1 标准库源码（API 基准）。
3. 上游仓库 <https://github.com/davidapp/rtcbook>（MIT）。
4. 书籍目录与出版信息：豆瓣读书条目 36740026、电子工业出版社书目页。
