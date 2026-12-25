# 实施路线图

## 当前状态（2026-12-25）

全书 10 章移植、协议扩展和 macOS 稳定性收敛已经完成，项目进入“保持基线可验证、
补齐当前 RFC 基线缺口、再逐项迁移到现行标准”的阶段。

| 项目 | 状态 |
|------|------|
| Zig `0.17.1` 工具链 | 官方稳定版；`.zigversion`、`build.zig.zon`、技能与文档统一 |
| 构建与测试 | 133 个 Zig 文件；392/392 单测；`zig build verify` |
| macOS | 本机测试、格式、CLI 冒烟、平台降级与 Windows 交叉编译全部通过 |
| Windows | 仍保留 Media Foundation、WASAPI、OpenH264 运行时路径；0.17.1 需在 Windows 重新实测 |
| 课程 | 62 门；第 1-10 章移植完成，平台专用课程在 macOS 正常降级 |
| AI 协作 | 精简 `AGENTS.md` + `doc/ai/collaboration.md` + 1 个项目技能；3 个通用技能由全局环境提供 |
| 知识导航 | `doc/learning/README.md` + `doc/rfc/` 基线/现行标准/缺口矩阵 |
| 开源许可 | 原创代码与文档采用 Apache-2.0 或 MIT 双许可；第三方单独声明 |
| 外部源码 | <https://github.com/davidapp/rtcbook>，只链接不内置 |
| GitHub CI | Ubuntu、macOS、Windows 原生 `zig build verify`；非 Windows 交叉编译 Windows；Android/iOS 纯 Zig 编译检查 |

> 重要平台限制：部分 Windows 网络规避最初在 Zig 0.17.0 上实测，现作为保守约束
> 保留到 Windows + 0.17.1 复测；详见 `doc/zig/0.17-notes.md` 第 15 节。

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
| `ch04/02_mix_resample` | 两路正弦波混音/重采样 → WAV | ✅ 正常 0 削波；1.5 倍增益 45,760 样本削波 |
| `audio/preprocess.zig` | VAD/AGC 简化版 | ✅ 极静→响 0 削波；VAD 51% active |
| `audio/aec.zig` | NLMS 回声消除 + 双讲冻结 | ✅ 合成回声 ERLE 18.6 dB |
| `audio/fft.zig` + `audio/ans.zig` | radix-2 FFT + 谱减法 | ✅ 噪声尾部 −18.2 dB |
| `ch05/02_aec_ans` | 合成回声/噪声课程 | ✅ 5 s、双讲 1.03 s、四个 WAV |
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
| `rtc/x509.zig` | 最小 X.509 DER（P-256）、签发、链验证与 CRL | ✅ 自签名/CA 签发、有效期、CA 位、keyUsage、pathLen、SAN、签名、信任锚、CRL；OpenSSL 复核；`ch07/16_dtls_cert`、`ch07/19_dtls_chain` |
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

| 平台 | 当前状态 | 后续优先级 |
|------|----------|------------|
| macOS | 纯 Zig 模块、测试、CLI 与 Windows 交叉编译已验证；原生采集/音频仍是 stub | P0 开发主机；P2 原生后端 |
| Windows x64 | Media Foundation、WASAPI、OpenH264 路径完整；CI 增加 H.264 一帧冒烟 | P0 保持平台主路径 |
| Linux x64 | 代码具备 comptime 隔离，CI 原生运行测试 | P1 服务器主路径；P2 V4L2/ALSA |
| Android/iOS | CI 做 arm64 纯 Zig 编译检查；原生采集/渲染未建立 | P3 需要移动工具链、权限与生命周期设计 |

纯 Zig 模块必须全平台可编译；平台后端用 comptime 隔离。

## 质量门槛

每个阶段结束前必须满足：

1. `zig build verify` 通过，新增模块有边界/错误测试；
2. 当前主机与至少一个其他主要目标的编译路径不被占位实现破坏；
3. 至少一个可运行课程演示该阶段核心概念；
4. `doc/rtcbook/chapter-map.md` 与 `doc/roadmap.md` 状态更新；
5. 无未解释的第三方依赖；
6. 没有把书籍正文、图表或随书源码树提交进仓库；外部参考只保存链接与逻辑路径映射。

## 近期下一步（建议顺序）

### 阶段 A：基线稳定化（本轮完成）

- 统一 Zig `0.17.1`，修复 macOS 非 Windows stub，增加 `zig build verify`。
- 重构 AI 协作入口、课程专属项目技能、全局通用技能路由、学习路线与 RFC 索引。
- 用实测结果修正 README、setup、status、overview 和路线图。

验收：macOS `zig build verify`、392/392 测试、平台降级冒烟、
`zig build -Dtarget=x86_64-windows` 以及 Android/iOS `compile-check` 通过。

### 阶段 B：补齐当前协议基线

优先在现有线格式内完成，不混入标准升级：

1. X.509 `nameConstraints`、OCSP、间接/delta CRL。
2. TURN 控制连接 TLS、完整入站 peer 运行时和事务重传缓存。
3. SCTP I-DATA、AUTH 密钥管理 chunk、多路径 cwnd/SACK 统计。
4. SRTP `KeySchedule` 自动接入 `Context`；ICE 常驻事件循环与 TURN 候选收集。
5. RTCP RFC 8888 CCFB 与现有 TWCC 的对照实现。

### 阶段 C：现行标准迁移

每项都保留旧基线测试并增加迁移开关或独立模块：

1. STUN RFC 5389 → RFC 8489（优先 MESSAGE-INTEGRITY-SHA256）。
2. TURN RFC 5766 → RFC 8656。
3. SCTP RFC 4960 → RFC 9260。
4. SDP RFC 4566 → RFC 8866。
5. DTLS 1.2 RFC 6347 → DTLS 1.3 RFC 9147。

### 阶段 D：平台与端到端能力

1. 给 macOS 增加 AVFoundation/CoreAudio 后端，给 Linux 增加 V4L2/ALSA；继续保留 stub。
2. 补齐 Opus/fMP4、可控真实 SFU 子集和质量工具回归门禁。
3. 在 Windows 0.17.1 复测全部平台课程，并把 Linux/macOS/Windows 验证记录固化到 CI 或等价自动流程。
4. 保持 legacy 颜色向量（850 条）与 exact 向量（1372 条）分离，不以 exact 静默改变兼容输出。

## 风险登记

| 风险 | 影响 | 缓解 |
|------|------|------|
| Zig 0.17 API 继续变化 | 编译失败/返工 | 以本地 stdlib 为准；封装薄层；CI 固定版本 |
| 平台采集/渲染复杂 | 进度拖延 | 接口先行；文件/合成数据闭环；后端可替换 |
| 编解码器工作量大 | 无法完成 | 解析优先，解码用 C 库 |
| 主机序协议字段 | 互通错误 | 显式端序 API + 字节布局测试 |
| 实时测试不稳定 | 假失败 | 离散事件模拟；避免依赖 sleep |
| 书籍内容版权 | 法律风险 | 只写摘要与自己的实现；引用上游 MIT 代码 |
