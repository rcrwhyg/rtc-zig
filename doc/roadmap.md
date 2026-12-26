# 实施路线图

## 当前状态（2026-12-25）

项目已经完成“课程可运行、基线可验证、缺口可追踪”的收敛，但还没有完成
“随书全部平台示例逐一移植”“完整跨平台媒体栈”或“生产级 WebRTC 实现”。
当前进入“补齐教学协议基线、建立主力平台原生后端、清理 Zig 工程债务、再做
现行标准迁移”的阶段；Rivulet 边界把生产责任与教学/上游候选分开。

| 项目 | 当前事实 |
|------|----------|
| Zig `0.17.1` 工具链 | 官方稳定版；`.zigversion`、`build.zig.zon`、技能与文档统一 |
| 构建与测试 | 137 个 Zig 文件；64 门课程；407 个测试声明；`zig build verify` 通过 |
| 源码覆盖 | 外部参考仓库包含 `Common/` 和 `ch01`-`ch04`；`ch04` 仅枚举音频设备。Zig 参考主线覆盖可核对源码，并以明确标注的原创实验补足平台、预处理和目录第 5-10 章主题 |
| macOS | 主机测试、格式、CLI 冒烟、平台降级与 Windows 交叉编译通过；原生采集/音频仍是 stub |
| Windows x64 | 有 Media Foundation、WASAPI、固定 SHA-256 的 OpenH264 路径；已配置原生 CI 冒烟，待下一次 Actions 实测确认 |
| Linux x64 | 原生运行纯 Zig 测试；V4L2/ALSA 后端尚未实现 |
| Android/iOS | arm64 纯 Zig `compile-check`；不是设备运行时或移动采集/渲染支持 |
| 协议状态 | 线格式、状态机、向量和 loopback 子集已具备；各协议缺口以 `doc/rfc/` 与本文 `P1` 为准 |
| RFC 治理 | `doc/rfc/status.json` + `tools/check_rfc_status.py`；离线检查进入 CI，每周联网巡检 RFC Editor 元数据 |
| Rivulet 边界 | R0 已完成强参考与归属矩阵；当前无包依赖；R1-R3 等待可锁定发布包、适配层和 CI 门禁 |
| GUI 教学工作台 | G0 二次复验与三项交互修复复测通过，依赖门禁未通过（`doc/architecture/gui.md`）；mac 冷启动/原生窗口、Windows 编译、Linux 源码编译、动态 I420、ReleaseSafe 和用户手动文件对话框/中文 IME/Resume/剪贴板/布局抖动均已验；Linux 原始依赖链/离线重建与第三方依赖批准仍未通过 |
| AI 协作 | `AGENTS.md` + `doc/ai/collaboration.md` + 1 个项目技能；通用 Zig/RTC 规则由全局技能提供 |
| 开源许可 | 原创代码与文档采用 Apache-2.0 或 MIT 双许可；第三方单独声明 |
| 外部源码 | <https://github.com/davidapp/rtcbook>，只链接不内置 |

> 重要平台限制：部分 Windows 网络规避最初在 Zig 0.17.0 上实测，现作为保守约束
> 保留到 Windows + 0.17.1 复测；详见 `doc/zig/0.17-notes.md` 第 15 节。

### 完成度定义

“可编译”“有课程”“符合标准”“全平台可用”是四个不同结论，后续工作必须使用
同一套标签：

| 标签 | 含义 | 证据要求 |
|------|------|----------|
| 参考移植 | 对照 `davidapp/rtcbook` 的可观察行为实现 | 源路径映射、字节/行为差异记录、测试 |
| 标准库替代 | Zig 标准库已有等价能力，不再机械翻译 C++ | API 映射与调用方测试 |
| 平台替换/后端 | 保留统一接口，底层改用另一套平台 API | 当前平台实测 + 其他目标编译/降级 |
| 原创扩展 | 上游没有可运行工程，按已核实目录主题与公开标准独立设计 | 明确标注原创、独立向量或合成实验 |
| 计划中 | 尚未实现，不得使用完成勾选或过去时 | 路线图 ID、验收条件、风险 |

`✅` 只表示该模块/课程在当前仓库有实现和验证证据，不等于完整 RFC 一致性，
也不等于 Windows、macOS、Linux、Android、iOS 都能原生运行。

### 平台与验证矩阵

| 平台 | 纯 Zig 模块 | 原生媒体后端 | CI/本机证据 |
|------|-------------|--------------|-------------|
| macOS arm64 | 已运行 | 无；AVFoundation/CoreAudio 计划中 | 本机 `zig build verify`、ReleaseSafe/ReleaseFast、平台降级和跨编译 |
| Windows x64 | 已运行 | Media Foundation、WASAPI、OpenH264 | CI 原生 `verify` + OpenH264 冒烟配置；0.17.1 行为待 CI 确认 |
| Linux x64 | 已运行 | 无；V4L2/ALSA 计划中 | CI 原生 `verify` 与 RFC 离线检查 |
| Android arm64 | 编译检查 | 无；Camera/AAudio 计划中 | CI `compile-check`，不运行设备课程 |
| iOS arm64 | 编译检查 | 无；AVFoundation/CoreAudio 计划中 | CI `compile-check`，不运行设备课程 |

CI 的移动端任务只证明纯 Zig 代码可为目标编译。浏览器 WebRTC、真实 NAT/TURN、
摄像头、麦克风和移动设备运行时必须单独列为互操作或设备验收，不能由单元测试
数量替代。

可选 GUI 不属于当前 `zig build verify` 的默认构建。`G0` 通过前不向根 manifest
添加 GUI 依赖；目标平台、依赖来源和 renderer 在 [`architecture/gui.md`](architecture/gui.md)
按闸门记录，不把桌面窗口能力与移动端运行时承诺混为一谈。

## 阶段 0：基础设施（已完成）

验收：

- `zig build test` 全部通过；
- `zig build fmt-check` 通过；
- `zig build run -- list` 与 `run ch01/00_hello_world` 可运行；
- 文档能回答“这本书讲什么、C++ 代码在哪、Zig 对应哪里”。

## 阶段 1：第 1 章与公共网络层

目标：完成信息/文本/网络的最小闭环，并具备可复用的 TCP 服务端/客户端。

| 工作项 | 交付 | 验收 |
|--------|------|------|
| `common/net.zig` | 地址解析、监听、连接、精确收发、分帧 | ✅ 本机回环 echo 测试 |
| `common/time.zig` | 单调计时、毫秒/微秒转换、sleep 封装 | ✅ 计时误差与单调性测试 |
| `common/msg_queue.zig` | 有界队列、关闭、统计 | ✅ 并发生产者/消费者测试 |
| `ch01/01_buffer_viewer` | 读取文件并输出 hex/ASCII 视图 | ✅ 与 `xxd` 逐字节 `diff` 一致 |
| `ch01/02_text_viewer` | UTF-8 校验、码点统计、非法序列定位 | ✅ 全部错误类别有测试 |
| `ch01/03_hello_rtc_server` | 多客户端、ID、名字、广播、单播 | ✅ 本机端到端演示 |
| `ch01/04_hello_rtc_client` | 连接、SETNAME、GETINFO、BROADCAST、SENDTEXT | ✅ 本机端到端演示 |
| 协议层补全 | 所有 CS/SC 消息编解码 | ✅ 字节布局测试 |

风险：

- Zig 0.17 Windows 后端缺少连接超时/超时读，且跨线程 `shutdown` 不安全；当前用同步流程规避。
- C++ 的主机序文本长度必须兼容；协议层提供显式端序参数。
- 与 C++ 示例的编解码层和活体 socket 互通均已完成，见 `doc/rtcbook/hello-protocol.md` 第 9、10 节。

## 阶段 2：第 2-3 章 视频

目标：从 BMP/I420 到采集接口与有界渲染队列；平台后端 Windows 优先。

| 工作项 | 交付 | 验收 |
|--------|------|------|
| `video/format.zig` | PixelFormat、Rect、Rotation、ScaleMode | ✅ 行跨度/帧大小含奇数尺寸；与 24bit.bmp 实际字节数一致 |
| `video/frame.zig` | 帧容器、stride、时间戳、所有权 | ✅ 平面视图、复制独立性、错误路径 |
| `video/color.zig` | BT.601/709、limited/full | ✅ 850 条上游基准逐字节一致；BT.709 full 为扩展 |
| `video/convert.zig` | BGR24/YUY2 ↔ I420、I420 → RGB24/BGRA | ✅ 奇数尺寸、stride、往返一致性 |
| `video/i420.zig` | copy/crop/scale/rotate/mirror | ✅ 旋转/镜像/裁剪/点采样，含奇数尺寸与错误路径 |
| `file/bmp.zig` | 24/32 位读写、行对齐、自底向上 | ✅ 与样本文件及独立实现交叉验证 |
| `ch02/01_bitmap_viewer` | BMP → PPM/终端预览 | ✅ 头部/四角/ASCII 预览 |
| `video/render_queue.zig` | 有界队列、丢帧策略、节奏 | ✅ 实测 60→30 丢一半，延迟封顶 |
| `ch03/01_render_queue` | 队列课程 | ✅ 源/渲染帧率、策略、延迟统计 |
| `file/avi.zig` | RIFF/AVI 解析、帧提取 | ✅ 样本 901 帧、4 关键帧，与独立解析器一致 |
| `ch03/04_avi_player` | 容器信息、关键帧、NAL 切分 | ✅ 与 `idx1` 抽样一致 |
| `video/capture.zig` + Windows | 设备枚举、格式、回调 | ✅ HP 相机：640×360@30 协商，暗光实测 9 fps |
| `video/platform/windows_mf.zig` | Media Foundation Source Reader 后端 | ✅ 枚举/打开/RGB32/YUY2 → I420/回调/停止 |
| `ch02/04_capture_queue` | 采集 → 有界队列 → 消费 | ✅ 合成 60→30 实测 oldest 32.9 ms / newest 121.5 ms 平均延迟 |
| `codec/h264.zig` + `ch03/05_avi_decode` | OpenH264 解码 H.264 → I420 | ✅ 样本 250 帧 820 ms（305 帧/秒），无解码错误 |
| `ch03/06_avi_playback` | 解码 → 有界队列 → 按帧率消费 | ✅ 30/30 无丢帧；慢消费仅丢 56/120，延迟封顶 |

风险：

- 平台采集 API 复杂、权限/驱动差异大；接口先稳定，后端可替换。
- 真实摄像头不可用于 CI；用合成帧与录制样本测试核心逻辑。

## 阶段 3：第 4-5 章 音频与同步

| 工作项 | 交付 | 验收 |
|--------|------|------|
| `audio/format.zig` | 采样格式、声道、帧描述 | ✅ u8/s16/s24/s32/f32，交错；帧几何测试 |
| `audio/frame.zig` | 单所有者 PCM 帧 | ✅ 副本独立、时间戳保留 |
| `audio/wav.zig` | 流式读写、chunk 对齐 | ✅ 严格校验块对齐/字节率；奇数字节 padding |
| `audio/tone.zig` | 正弦波测试信号 | ✅ S16/F32；峰值/RMS/过零测试 |
| `ch04/01_wav_info` | 解析并打印 WAV 信息 | ✅ 生成 440 Hz 后自解析；Python `wave` 交叉验证 |
| `audio/resample.zig` | 线性 + 多相 | ✅ 线性；48k→16k 长度/峰值/过零一致 |
| `audio/mixer.zig` | 混音、增益、限幅 | ✅ 削波前峰值与超限样本计数 |
| `ch05/03_mix_resample` | 两路正弦波混音/重采样 → WAV | ✅ 正常 0 削波；1.5 倍增益 45,760 样本削波 |
| `audio/preprocess.zig` | VAD/AGC 简化版 | ✅ 极静→响 0 削波；VAD 51% active |
| `audio/aec.zig` | NLMS 回声消除 + 双讲冻结 | ✅ 合成回声 ERLE 18.6 dB |
| `audio/fft.zig` + `audio/ans.zig` | radix-2 FFT + 谱减法 | ✅ 噪声尾部 −18.2 dB |
| `ch04/05_aec_ans` | 合成回声/噪声课程 | ✅ 5 s、双讲 1.03 s、四个 WAV |
| `audio/device.zig` + Windows | WASAPI 枚举/采集/渲染 | ✅ 本机麦克风/扬声器验证 |
| `ch04/03..05` | 设备枚举、采集 WAV、渲染正弦 | ✅ 采集 198 包/2 s；渲染 97,056 帧/2 s |
| `av/sync.zig` | 音频主时钟 + 视频 wait/present/drop | ✅ 单测覆盖位置换算与三种决策 |
| `ch05/01_av_sync` | AVI + 正弦音，统计偏差/丢帧 | ✅ 2 分钟 3604 帧 0 丢帧，偏差 avg 7.9 ms |

风险：

- WASAPI/COM 的 Zig 绑定工作量大；先做文件级闭环。
- AEC 需要真实双端信号；第一版只做模拟实验。

## 阶段 4：第 6 章 编解码

| 工作项 | 交付 | 验收 |
|--------|------|------|
| `codec/deflate.zig` | 封装 `std.compress.flate` | ✅ raw/zlib/gzip；Python 双向解压 |
| `ch06/01_deflate` | 压缩/解压课程 | ✅ 64 KiB → 2,166 B（3.30%） |
| `file/jpeg.zig` | 标记解析 + baseline 解码 | ✅ 4:4:4/4:2:0；ffmpeg 对照最大差 3 |
| `file/mp4.zig` | box 解析、样本表 | ✅ 160×120/10 帧 avc1 样本 |
| `ch06/02_jpeg_viewer` | baseline → RGB/PPM | ✅ 32×32 4:4:4 逐像素 ≤3 |
| `ch06/03_mp4_info` | 打印轨道与样本表 | ✅ 10 样本、1 关键帧、偏移合法 |
| `codec/h264.zig`（可选） | Annex B/NAL 解析；OpenH264 绑定 | ✅ 250 帧 305 帧/秒 |
| `codec/opus.zig`（可选） | Ogg/Opus 包解析；libopus 绑定 | 解码一段 |

风险：

- 解码器工作量大；优先“解析 + 外部库”，不自己写完整解码器。
- 许可证与二进制分发需要确认。

## 阶段 5：第 7-8 章 信令与传输

| 工作项 | 交付 | 验收 |
|--------|------|------|
| `rtc/sdp.zig` | SDP 解析/生成、Offer/Answer | ✅ 文本往返 + 交集；`ch07/02_sdp` |
| `rtc/stun.zig` | Binding Request/Response | ✅ 头/属性/XOR-MAPPED-ADDRESS、MI/FP、长期密钥；`ch07/03_stun` |
| `rtc/ice.zig` | 候选、配对、连通性检查、角色冲突与 consent、restart 与 TCP 候选 | ✅ SDP 候选、foundation、剪枝、状态机、带完整性的检查；真实 UDP 角色冲突/487/consent；重启的双凭据轮换与清单/consent 重置；RFC 6544 配对与被动侧剪枝；`ch07/07_ice`、`ch07/21_ice_udp`、`ch07/24_ice_restart`、`ch07/25_ice_tcp` |
| `rtc/turn.zig` | Allocate/Refresh/Permission/Bind、nonce、EVEN-PORT、Connect/ConnectionBind | ✅ 消息与 ChannelData；24 字符 stateless nonce；EVEN-PORT/RESERVATION-TOKEN；RFC 6062 编解码；`ch07/08_turn`、`ch07/26_turn_auth` |
| `rtc/turn_server.zig` | UDP 中继服务器、多用户认证、权限/频道超时、TCP allocation | ✅ 分配/刷新/权限/绑定/双向媒体/过期；401/438/441/486/442；配额；EVEN-PORT 预留；Connect/ConnectionBind 状态机；`ch07/22_turn_relay`、`ch07/26_turn_auth`、`ch07/27_turn_tcp` |
| `rtc/sctp.zig` | SCTP/DataChannel 编解码、AUTH、部分可靠与流复位 | ✅ CRC-32c、DATA/SACK/INIT、DCEP、FORWARD-TSN、RE-CONFIG、AUTH、HEARTBEAT-ACK、add-streams；`ch07/09_sctp`、`ch07/28_sctp_auth`、`ch07/30_sctp_reconfig` |
| `rtc/sctp_runtime.zig` | 发送端拥塞控制、RTO、重传队列、多路径与 PMTU | ✅ 慢启动/拥塞避免/快速重传/超时、SSN 重置、PathMtu、PathSet 心跳选主；`ch07/23_sctp_runtime`、`ch07/29_sctp_paths` |
| `rtc/dtls.zig` | DTLS 记录层/握手/认证 | ✅ cookie、X25519、PRF、AES-GCM、Finished、分片/重传、ECDSA ServerKeyExchange、CertificateVerify；`ch07/06_dtls`、`ch07/11_dtls_link`、`ch07/15_dtls_auth`、`ch07/17_dtls_verify` |
| `rtc/x509.zig` | 最小 X.509 DER（P-256）、签发、链验证、名称约束、CRL 与 basic OCSP | ✅ 自签名/CA 签发、有效期、CA 位、keyUsage、pathLen、SAN（IPv4/IPv6/URI/DNS）、dNS/URI/iPAddress nameConstraints、信任锚、直接/间接 CRL、CRLNumber、DeltaCRLIndicator、CertificateIssuer/reasonCode、basic OCSP；OpenSSL 复核；`ch07/16_dtls_cert`、`ch07/19_dtls_chain`、`ch07/31_crl_indirect` |
| `rtc/srtp.zig` | SRTP/SRTCP AES-CM/HMAC-SHA1（含 MKI/KDR）与 AES-128/256-GCM（含 MKI） | ✅ RFC 3711 KDF/AES-CM 向量；RFC 5764 导出；SRTCP/重放/ROC；MKI 两种布局；非零 KDR（Node 向量）；RFC 7714 §16/§17 向量；`ch07/12_srtp`…`ch07/20_srtp_kdr` |
| `rtc/rtp.zig` / `rtcp.zig` | 包解析、序列号、SR/RR/SDES | ✅ RTP 头/扩展；RTCP SR/SDES/BYE；`ch07/04_rtp_rtcp` |
| `rtc/rtcp_fb.zig` | NACK/PLI/FIR/REMB/TWCC | ✅ 游程与状态向量块、带宽指数编码；`ch07/05_rtcp_feedback` |
| `rtc/jitter_buffer.zig` | 重排、等待、丢帧 | ✅ 调度表 + 自适应延迟；`ch08/02_jitter_buffer` |
| `rtc/pacer.zig` | 平滑发送 | ✅ 漏桶 + 突发信用；`ch08/01_congestion` |
| `rtc/congestion.zig` | 延迟/丢包估计、目标码率 | ✅ 斜率 + 丢包 AIMD + TWCC 桥接；`ch08/01_congestion` |
| `rtc/recovery.zig` | NACK 缓存、XOR FEC | ✅ 4+1 FEC、丢包模拟；`ch08/03_recovery` |

风险：

- NAT/ICE 的真实行为难以在单机复现；用可注入的模拟网络。
- 不要在没有安全设计的情况下暴露到公网。

## 阶段 6：第 9-10 章 架构与指标

| 工作项 | 交付 | 验收 |
|--------|------|------|
| `rtc/pipeline.zig` | Node 接口、背压、指标 | ✅ 同步有界通道与三种策略；`ch09/01_pipeline` |
| `rtc/metrics.zig` | 成功率、延迟、卡顿、码率 | ✅ 直方图分位与会话指标；`ch10/01_metrics` |
| 质量评估 | PSNR/SSIM（可选 VMAF） | ✅ PSNR/SSIM + Python 向量；VMAF/PESQ/POLQA 由外部工具验收（`ch10/03_quality_tools` + `doc/rtc/quality-external.md`） |
| 弱网模拟 | 丢包/延迟/抖动注入 | ✅ 第 8 章的均匀/突发丢包与抖动注入 |
| 架构课程 | Mesh/SFU/MCU 模拟 + 真实回环 | ✅ 带宽/CPU 对比（`ch09/02_topology`）与 3 客户端真实 UDP 中继（`ch09/03_loopback`） |

## 平台优先级

| 平台 | 已有能力 | 主要缺口 | 优先级与目标 |
|------|----------|----------|--------------|
| macOS arm64 | 纯 Zig 测试、CLI、平台降级、跨编译 | AVFoundation 采集、CoreAudio 采集/渲染 | P1 主力开发主机；优先建立原生媒体后端 |
| Windows x64 | Media Foundation、WASAPI、固定哈希 OpenH264 | 0.17.1 原生 CI 复测、网络规避复核 | P0 保持主运行路径；先确认现有后端 |
| Linux x64 | CI 原生运行纯 Zig 测试 | V4L2、ALSA | P2 服务器主路径；补采集/音频后端 |
| Android/iOS | arm64 纯 Zig `compile-check` | SDK/设备运行、权限、生命周期、Camera/AAudio/AVFoundation | P3 先稳定接口和编译门禁，环境具备后再做设备运行时 |

纯 Zig 模块必须全平台可编译；平台后端用 comptime 隔离。

## 质量门槛

每个里程碑结束前必须满足：

1. `zig build verify` 通过，新增模块有边界/错误测试；
2. 当前主机与至少一个其他主要目标的编译路径不被占位实现破坏；
3. 至少一个可运行课程演示该阶段核心概念；
4. `doc/status.md`、`doc/roadmap.md`、`doc/rtcbook/chapter-map.md` 与 `doc/rfc/` 状态同步；
5. 无未解释的第三方依赖；
6. 没有把书籍正文、图表或随书源码树提交进仓库；外部参考只保存链接与逻辑路径映射；
7. 协议改动必须包含精确布局、截断/边界输入、错误路径和向量或独立工具证据；
8. 未支持平台必须返回明确错误并可编译，不得用公开 API 的 panic 代替能力检查；
9. 计划项只能写 **planned**，完成项必须附可复现命令或测试证据。

## 后续工作目标与里程碑

以下 ID 作为后续任务和提交说明的稳定引用。协议与平台两条工作流可以并行，但同一
里程碑不得把“计划完成”写成“已经完成”。

### M0：可信基线（本轮完成）

已完成：

- Zig `0.17.1`、137 个 Zig 文件、64 门课程、407 个测试声明；本机 `zig build verify`
  通过，ReleaseSafe/ReleaseFast 测试通过，Windows 交叉编译和 Android/iOS
  `compile-check` 通过。
- P0 协议加固：TURN channel 范围收敛到 `0x4000..0x4FFF`，成功 Allocate 按事务
  ID 重放原响应，不同事务返回 437；DTLS/ICE/SRTP/UTF-8/TWCC 的外部输入路径清理了
  断言和 `unreachable` 风险；OpenH264 固定 SHA-256 并通过规范化绝对路径加载。
- RFC 治理：`doc/rfc/status.json` 为机器可读基线，`tools/check_rfc_status.py
  --offline` 进入 CI，RFC Editor 联网检查由周工作流执行。
- 完成度口径：本文件定义参考移植、标准库替代、平台后端、原创扩展和计划中五类，
  并把平台矩阵与协议缺口作为后续验收依据。

验收命令：

```sh
zig build verify --summary all
zig build test -Doptimize=ReleaseSafe --summary all
zig build test -Doptimize=ReleaseFast --summary all
zig build -Dtarget=x86_64-windows --summary all
zig build compile-check -Dtarget=aarch64-linux-android --summary all
zig build compile-check -Dtarget=aarch64-ios --summary all
python3 tools/check_rfc_status.py --offline
```

### M1：补齐当前协议基线（P1，先做）

目标是在现有线格式内补齐运行时和验证缺口，不把新 RFC 迁移混进这些任务。
M1-M4 定义的是 `rtc-zig` 的教学验证基线或 `upstream-candidate`，不表示本仓库
成为这些协议的生产 owner；生产实现与长期维护按 `doc/architecture/rivulet.md`
归 Rivulet。

| ID | 工作项 | 完成条件 |
|----|--------|----------|
| `P1-X509` | X.509 约束与撤销补齐（核心完成） | IPv6 SAN、nameConstraints、basic OCSP、间接/delta CRL（CRLNumber/DeltaCRLIndicator/IDP/CertificateIssuer/removeFromCRL）完成并由 OpenSSL 复核；后续独立项：OCSP 委托 responder/EKU/RFC 9654 Nonce/HTTP、directoryName constraints |
| `P1-TURN` | 控制连接 TLS、完整入站 peer 运行时、通用事务缓存（核心完成） | 通用事务缓存、pending/完成 Connect 重放、Refresh(0) 后重放、真实 loopback 入站 peer、最小 TLS 1.2 控制连接（C02B/X25519/P256/AES-GCM）已完成；后续独立项：TLS 1.3、会话恢复、重协商、ALPN、客户端证书 |
| `P1-SCTP` | I-DATA、AUTH 密钥管理（HMAC ID 0）、按路径 SACK/cwnd、Incoming SSN Reset | 按 Rivulet 边界先记录教学/上游归属；完成分片/重组/丢弃/重传/密钥轮换和路径切换测试；与现有 DATA/AUTH 路径共存，不宣称第二套生产 SCTP 栈 |
| `P1-SRTP` | `KeySchedule` 自动接入 `Context`；明确 AES-f8 边界 | 跨 KDR interval、乱序、旧包拒绝和自动索引选钥测试；AES-f8 要么实现，要么在 API/文档明确不支持 |
| `P1-ICE` | 常驻事件循环、consent 调度、TURN 候选自动收集 | 时间由调用方注入的可测试事件循环；候选收集与 TURN 失败回退；现有 loopback 课程迁移到新调度器 |
| `P1-RTCP` | RFC 8888 CCFB（FMT=11） | 精确布局、状态块边界、与现有 TWCC 同轨迹对照；不把草案 TWCC 改称 RFC |

执行顺序建议：`P1-X509` → `P1-TURN` → `P1-SCTP` → `P1-SRTP` → `P1-ICE` →
`P1-RTCP`。每项都要更新 `doc/rfc/`、`doc/status.md`、`doc/rtc/advanced.md` 和课程表。

### M2：平台后端与真实运行（P1/P2）

| ID | 平台 | 工作项 | 完成条件 |
|----|------|--------|----------|
| `P1-MAC` | macOS | AVFoundation 采集、CoreAudio 采集/渲染 | 统一接口不暴露 Apple 类型；权限/设备缺失返回明确错误；合成数据和硬件冒烟分离；不把 macOS stub 当成实现 |
| `P0-WIN` | Windows x64 | 0.17.1 原生 CI 复测、现有网络规避复核 | 原生 CI 真正跑通 `verify`、OpenH264 一帧解码和平台降级；记录 Windows 专属限制 |
| `P2-LINUX` | Linux x64 | V4L2 采集、ALSA 采集/渲染 | 编译与接口测试先通过，服务器端无设备测试可用合成帧/合成音频 |
| `P3-MOBILE` | Android/iOS | 保持编译门禁，补后端接口契约 | 先记录权限、生命周期、线程和 SDK 限制；只有环境具备时才增加真实设备/模拟器运行时，不能把 `compile-check` 写成移动支持 |

### M3：Zig 工程债务与验证深度（P2）

- `P2-ZIGAPI`：替换 10 处 `std.fmt.allocPrint`；Windows 系统库显式
  `.use_pkg_config = .no`；消除 WASAPI `shared_error` 跨调用全局状态；公开 stub
  不再使用 `unreachable`。
- `P2-MODULES`：按 `wire` / `state` / `runtime` / `vector` 拆分超长模块，优先
  `dtls.zig`、`srtp.zig`、`sctp.zig`、`turn_server.zig`、`x509.zig`、`ice.zig`。
- `P2-ALLOC`：为 SDP、STUN、DTLS、X.509、SCTP、JPEG、MP4 等外部字节解析器加入
  `std.testing.checkAllAllocationFailures` 或等价 OOM 注入，并增加 property/fuzz
  用例；所有失败路径不得泄漏或 panic。
- `P2-RUNTIME`：Hello 服务端提供可取消的关闭路径，避免客户端不断开时 `stop` 长时间
  阻塞；发送队列保留有界语义并避免不必要的 O(n) 头部删除。
- `P2-INTEROP`：把 Wireshark/OpenSSL/Node/ffmpeg/Python 独立脚本纳入定期或手动 CI，
  区分“官方向量”“独立脚本”“loopback”“真实外部互通”四层证据。

### M4：现行标准迁移（P2）

每项保留旧基线测试并增加独立模块或显式兼容开关：

| 当前基线 | 迁移目标 | 重点 |
|----------|----------|------|
| SDP RFC 4566 | RFC 8866 | 新语法属性、兼容解析与旧测试 |
| STUN RFC 5389 | RFC 8489 | MESSAGE-INTEGRITY-SHA256、nonce/事务规则 |
| TURN RFC 5766 | RFC 8656 | ADDRESS-FAMILY、TLS/权限/事务层 |
| SCTP RFC 4960 | RFC 9260 | I-DATA、AUTH 密钥管理、拥塞与重配置 |
| DTLS 1.2 RFC 6347 | DTLS 1.3 RFC 9147 | 独立记录/握手层，不能静默替换 1.2 |

`tools/check_rfc_status.py` 负责发现替代链漂移，`doc/rfc/status.json` 负责固定
机器可读映射；两者不替代 RFC 原文核对、向量和互操作测试。

### M5：教学与能力扩展（P3）

1. Opus/Ogg、fMP4、FLV、ZIP 与 FFmpeg 封装：先做格式/封装，解码优先复用外部库，
   引入前记录许可证和依赖边界。
2. 可控真实 SFU 子集：SSRC/序列号重写、选择性转发、订阅管理、拥塞反馈闭环；
   先以三端 loopback 和指标验收。
3. 质量与算法进阶：AEC 延迟估计/非线性回声、ANS 噪声跟踪、GCC/BBR 风格拥塞控制、
   自适应 FEC；每项都要有独立基准，不能只以合成演示代替算法正确性。
4. 移动端真实运行时作为独立阶段，不在缺少 SDK/设备环境时提前承诺时间表。

### G：可选 GUI 教学工作台（P1-P3）

方案、候选调研和依赖边界以 [`architecture/gui.md`](architecture/gui.md) 为准。
GUI 是独立可选宿主，不把窗口/框架/渲染库类型带入核心库；默认 CLI 和无头构建
继续作为权威自动化入口。借鉴 `nz` 的 native、无 webview、单一模型多视图和依赖
闸门，但不把尚未拍板的 `nz` GUI 框架当作已选型。

| ID | 目标 | 完成条件 |
|----|------|----------|
| `G0-GUI-GATE` | 选型与隔离原型（二次复验与交互修复复测通过，依赖门禁未通过） | 已验证原始 DVUI URL+hash 冷启动（临时 Git proxy 配置）、mac 原生窗口、Windows 编译、Linux 源码交叉编译 `49/49`（两项包路径覆盖）、动态 I420 播放、ReleaseSafe `6.7 MB`；用户复测文件对话框、中文 IME、Pause/Resume、剪贴板和缩放抖动通过；仍需 Linux 原始依赖 hash/离线重建及第三方依赖批准，不进入 G1 |
| `G1-GUI-BUFFER` | 可选桌面宿主 + BufferViewer 纵向切片 | 独立 GUI 包/入口；打开文件、hex/ASCII、宽度/大小写、选择区、hex/Base64 转换；模型和向量与 CLI 共用；macOS 运行时冒烟通过，Windows 编译通过；`zig build verify` 保持纯 headless |
| `G2-GUI-MEDIA` | 图像、视频与音频工作区 | 复用单所有者帧、有界队列和平台后端，提供缩放/像素检查、帧步进/时间轴、波形/播放状态和丢帧指标；硬件能力按平台矩阵标注，合成/文件素材可在无设备时验证 |
| `G3-GUI-RTC` | 协议与运行时观察器 | 基于 M1 类型化模型和注入式会话显示 SDP/RTP/RTCP/TURN/SCTP 字段、事务时间线及拥塞/恢复/指标轨迹；不复制解析器，不接生产控制面 |

顺序：`G0` 可与 `M1` 并行但必须隔离；`G1` 在 `G0` 通过后开始；`G2` 依赖
对应平台媒体后端；`G3` 依赖稳定的会话模型。移动端 GUI 运行时在打包、权限和
设备验证具备前只记为 planned。

### R：Rivulet 集成门（跨阶段）

详细规则以 `doc/architecture/rivulet.md` 为准。当前只执行强参考，不提前假装
已经存在可复现的 Rivulet 依赖。

| ID | 目标 | 完成条件 |
|----|------|----------|
| `R0-RIVULET` | 强参考与边界基线（完成） | 归属矩阵、规则、课程技能、状态和路线图同步；现有模块完成 teaching/upstream 标签划分 |
| `R1-RIVULET-PKG` | 等待 Rivulet 发布可复用包 | 包归档具备独立 manifest、版本、公开 API、README、许可证/NOTICE，并有干净消费者和跨平台 CI 证据 |
| `R2-RIVULET-ADAPTER` | 窄适配与差分测试 | `src/integration/` 只经公开包导入；重叠协议具备 RFC 向量、差分用例、未支持平台行为和离线获取说明 |
| `R3-RIVULET-GATE` | 强依赖门禁 | `build.zig.zon` 锁定 URL+hash；集成、互通和许可证检查进入 CI；生产级能力不再在 `rtc-zig` 扩成第二套实现 |

`R1` 未完成前，任何 `teaching-only` 任务都不得把 `../rivulet` 写成构建依赖，
也不得复制 Rivulet 源码；`R2/R3` 完成后才按单项能力逐步切换为
`rivulet-backed`。

## 风险登记

| 风险 | 影响 | 缓解 |
|------|------|------|
| Zig 0.17 API 继续变化 | 编译失败/返工 | 以本地 stdlib 为准；封装薄层；CI 固定版本 |
| 平台采集/渲染复杂 | 进度拖延 | 接口先行；文件/合成数据闭环；后端可替换 |
| 编解码器工作量大 | 无法完成 | 解析优先，解码用 C 库 |
| 主机序协议字段 | 互通错误 | 显式端序 API + 字节布局测试 |
| 实时测试不稳定 | 假失败 | 离散事件模拟；避免依赖 sleep |
| 书籍内容版权 | 法律风险 | 只写摘要与自己的实现；引用上游 MIT 代码 |
| 完成度口径漂移 | 读者把教学子集误认为标准实现 | 使用完成度标签和平台矩阵；计划项写 planned |
| 平台能力被 compile-check 误报 | 跨端承诺失真 | 把编译、运行、硬件和外部互通分层记录 |
| `rtc-zig` 与 Rivulet 双线维护生产协议 | 缺陷和 RFC 语义漂移 | 应用 `doc/architecture/rivulet.md`；生产责权归 Rivulet，教学内核有界，缺口先上游提交 |
| Rivulet 发布包尚未稳定却被硬编码依赖 | 构建不可复现或阻断主任务 | 当前只强参考；满足 R1 后锁定 URL+hash，禁止本地 path 依赖 |
| GUI 目标膨胀为第二套生产客户端 | 学习主线被 UI 工程吞没、维护成本失控 | GUI 独立可选；只消费公开模型；生产能力归 Rivulet；`G0` 前不引入依赖 |
| GUI 框架或平台 API 渗入核心 | headless/CI 被破坏，其他平台编译失败 | 窗口/GPU/输入只放 GUI 适配层；默认 `zig build verify` 无 GUI 依赖；逐平台编译门禁 |
