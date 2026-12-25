# Rivulet 边界与复用策略

> 状态：accepted（2026-12-25）
>
> 决策：Rivulet 是 `rtc-zig` 的强参考、首选生产实现和共享行为基准。
> `rtc-zig` 是学习实验室，不是第二套生产级流媒体/RTC 栈。当前先执行强参考；
> 只有 Rivulet 提供可锁定、可复现的公开包后，才升级为强依赖。

Rivulet 是以纯 Zig 开发的流媒体服务器和库家族，目标包括 `rivulet-core`、
`rivulet-net`、`rivulet-media`、`rivulet-formats`、`rivulet-protocols`、
`rivulet-crypto-transport`、`rivulet-server`，并计划发布独立的
`rivulet-rtc`、`rivulet-srt` 等复用包。其架构决策见
<https://github.com/rcrwhyg/rivulet> 中的 `docs/adr/0005-library-family-monorepo.md`。

## 职责边界

| 项目 | 主要职责 | 不负责 |
|------|----------|--------|
| Rivulet | 生产级协议栈、运行时、网络/媒体/格式库、跨平台服务集成、性能、安全、互通和长期 RFC 维护 | 书籍教学、课程叙事和教学设计 |
| `rtc-zig` | 概念可观察的最小实现、课程、RFC 向量、差分测试、协议实验、学习路线和架构演示 | 第二套生产级流媒体服务器或完整 RTC 栈 |

依赖方向固定为 `rtc-zig -> rivulet-*`。Rivulet 不得依赖 `rtc-zig`，
`rtc-zig` 也不得通过 `davidapp/rtcbook` 或 Rivulet 的私有文件路径绕开公开边界。

## 当前能力归属

文件路径指本仓库当前代码。标签含义：

- **teaching-only**：保留用于课程、向量或机制演示；不宣称完整 RFC 一致性，
  不作为生产实现继续扩张。
- **upstream-candidate**：Rivulet 当前公开包尚未明确覆盖或尚未验证，可以先实验、
  补向量和整理差异；成熟后向 Rivulet 提交，不在本仓库长期维护第二份生产实现。
- **foundation-teaching**：属于学习基础，继续在本仓库维护；若 Rivulet 已提供共享
  生产格式或运行时，集成路径优先调用 Rivulet 公开 API。
- **rivulet-backed**：计划中的标签；只有锁定已发布的 Rivulet 包、通过窄适配层和
  验证门禁后才能使用。

| 范围 | 当前模块 | 标签 | 约束 |
|------|----------|------|------|
| RTC 协议与状态机 | `src/rtc/{sdp,stun,rtp,rtcp,rtcp_fb,dtls,srtp,ice,turn,turn_server,sctp,sctp_runtime}.zig` | teaching-only | 保留教学内核和已有测试；新增能力先查 Rivulet 公共 API 和归属矩阵，不继续扩建第二套生产协议栈 |
| RTC 传输算法 | `src/rtc/{congestion,pacer,jitter_buffer,recovery,pipeline,metrics}.zig` | teaching-only | 保留可解释的小模型和可重复轨迹；生产运行时、背压和指标由 Rivulet 承担 |
| 深入安全能力 | `src/rtc/{x509,tls_server}.zig` | upstream-candidate | 不得宣称生产安全实现；先确认 Rivulet 是否已有等价公开能力，再决定提交最小复现/测试向量或上游实现 |
| 网络与字节基础 | `src/common/`, `src/protocol/` | foundation-teaching | 保留教学用途；不发展为通用生产事件循环、连接池或服务器运行层 |
| 音视频基础与实验 | `src/video/`, `src/audio/`, `src/av/` | foundation-teaching | 色彩、I420、音频算法、同步和合成实验继续作为独立学习模块 |
| 容器与编解码课程 | `src/file/`, `src/codec/` | foundation-teaching | 保留迷你解析器和外部编解码器边界；生产 MP4/fMP4/TS/HLS/FLV 能力优先复用 Rivulet |
| 未来 Rivulet 集成 | `src/integration/rivulet.zig`（planned） | rivulet-backed | 仅经窄适配层导入 Rivulet 公开包；禁止在课程和领域模块中扩散内部路径导入 |

当前 `rtc-zig` 的 `src/rtc/` 有 20 个 Zig 文件、约 19,525 行。这些代码包含
课程、测试和历史实现，不能按行数直接删除；它们首先是教学资产。判断一个新任务
是否越界，应看它是否开始承担生产级完整性、安全、性能、互通和长期维护责任。

## 硬规则

1. **生产能力归 Rivulet。** 需要完整 RFC 覆盖、模糊测试、安全边界、性能、
   跨平台运行时或服务器集成的需求，优先由 Rivulet 提供。
2. **教学内核必须小而明确。** `rtc-zig` 可以为一个课程保留能看清字节布局或状态
   转换的最小实现，但必须标注 `teaching-only`、限定范围并附独立向量或错误测试，
   不得把它描述成完整标准实现。
3. **先查归属再写代码。** 新增流媒体/RTC 能力前，先检查本矩阵和 Rivulet 的
   公开 API；Rivulet 已有或已规划的同职责能力，不在 `rtc-zig` 另起生产实现。
4. **发现缺口先形成上游材料。** `rtc-zig` 负责最小复现、RFC 章节、向量和差分
   证据；修复应进入 Rivulet，然后锁定新的 Rivulet 发布版本。
5. **依赖必须收窄。** 正式集成只允许通过一个适配层调用 Rivulet 公开包；禁止访问
   Rivulet 私有模块、内部文件路径，禁止把 Rivulet 源码复制或 vendoring 到本仓库。
6. **不得使用本地路径依赖。** `../rivulet` 可以帮助本地阅读和比对，但不得写入
   `build.zig.zon`、提交的构建脚本或公开 CI。正式依赖必须锁定发布归档的 URL 和
   Zig package hash。
7. **Rivulet 也只能单向依赖。** 不得让 Rivulet 为适配本学习项目而反向导入
   `rtc-zig` 的类型或课程实现。
8. **现有实现可以保留但不可漂移为生产承诺。** 只有 Rivulet 对应能力、适配层、
   差分测试和迁移记录都成立后，才缩减或替换 `teaching-only` 实现，不能为了
   “去重”直接删除课程价值。

## 强参考与差分验证

在 Rivulet 发布包尚未可锁定前，强参考落实为：

- 每个重叠协议以 Rivulet 当前公开 API 和行为说明作为设计对照；
- 记录参考快照的 commit/日期和公开接口，不记录未提交的本地绝对路径；
- 对共享线格式增加精确字节向量、畸形输入和 Rivulet/独立实现的差分用例；
- 任何有意偏差记录 RFC 依据、兼容影响和退出条件，不静默扩散；
- 不把本地 round-trip 或同名函数结果当作真实互通证明。

## 升级为强依赖的门槛

满足以下条件前，`rtc-zig` 不添加 Rivulet 构建依赖，只保持强参考：

1. Rivulet 发布可独立消费的包归档，包内包含自己的 `build.zig`、
   `build.zig.zon`、README、许可证和 NOTICE；
2. 包有明确版本号和不可变引用，公共 API 与产品专属 API 边界清楚；
3. 干净消费者在 Zig 0.17.1 上可构建和测试，且不需要导入 Rivulet 的私有路径；
4. macOS、Linux、Windows 原生测试和其他目标编译检查纳入 Rivulet CI；
5. 依赖包可固定 URL 和 hash；首次获取后可离线构建，构建步骤本身不访问网络；
6. 许可证兼容，分发时保留 Rivulet 的许可证、NOTICE 和适用归属；
7. `rtc-zig` 的适配层、差分测试和 CI 集成门禁已经准备好。

达到门槛后，依赖只允许以 `url + hash` 固定在 `build.zig.zon`；是否把某个能力改为
`rivulet-backed` 必须单独记录，不能一次把所有课程都改成代理。

## 演进顺序

| ID | 阶段 | 完成条件 |
|----|------|----------|
| `R0-RIVULET` | 边界与强参考（已完成） | 本文件、规则、课程技能、状态和路线图同步；现有模块完成标签划分 |
| `R1-RIVULET-PKG` | 等待 Rivulet 发布包 | 至少 `rivulet-rtc` 或等价窄包达到上述发布门槛 |
| `R2-RIVULET-ADAPTER` | 窄适配与差分测试 | 一个适配层、一组重叠协议向量、干净消费者和跨平台 CI 通过 |
| `R3-RIVULET-GATE` | 强依赖门禁 | 锁定 URL+hash；集成、互通和许可证检查进入 CI；生产级新能力停止在 `rtc-zig` 重复实现 |

## 新任务判断

| 任务类型 | 默认决定 |
|----------|----------|
| 需要观察一个报文布局、算法或最小状态机 | 在 `rtc-zig` 写有界 `teaching-only` 实现和向量 |
| 需要可部署服务器、完整协议、并发运行时或性能/安全保证 | 使用 Rivulet；当前未发布则先形成适配设计，不新建生产实现 |
| Rivulet 缺少某项能力 | 在 `rtc-zig` 做最小复现和 `upstream-candidate`，向上游提交后锁定新版本 |
| 仅目录主题需要扩展但上述条件都不满足 | 记录为 planned，等待明确学习和上游边界 |

更改能力归属、依赖方向或包锁定方式时，同步更新本文件、`AGENTS.md`、
`.agents/skills/rtc-chapter/SKILL.md`、`doc/status.md` 和 `doc/roadmap.md`。
