# 当前断点

> 本文件记录**最后一次停止时的确切位置**。每次结束工作前更新它，换机器时先读它。
> 最后更新：2026-12-26。工具链基线：**Zig 0.17.1**。
> 代码断点：第 1-4 章参考主线已建立（含标准库替代、平台替换和明确缺口），
> 第 5-10 章为原创 Zig 教学实现；第 7 章运行时扩展、AI 协作、学习路线、RFC
> 索引、macOS 构建、GitHub 开源准备、跨平台 CI 和 P0 协议安全加固已拉通。
> Rivulet 强参考/未来强依赖边界已固化到 `doc/architecture/rivulet.md`。
> 可选 GUI 的调研与 G0-G3 路线已补充到 `doc/architecture/gui.md`；G0 二次复验与三项交互修复用户复测通过，但依赖门禁未通过，仍无 GUI 代码或依赖。
> 最新提交：以 `git log -1 --oneline` 为准。公开主线为 GitHub
> <https://github.com/rcrwhyg/rtc-zig>；Codeup 保留完整历史作为历史远端，
> GitHub 使用独立、干净的初始历史。
> 本轮未提交改动以 `git status` 为准；未提交内容不属于公开 HEAD。

## 现在在哪

项目共 137 个 Zig 文件、64 门课程、406 个测试声明。macOS + Zig 0.17.1 已实测：

- `zig build test --summary all`：406/406 通过；
- `zig build test -Doptimize=ReleaseSafe` 与 `ReleaseFast`：通过；
- `zig build verify`：测试、格式、课程清单和四个平台无关冒烟课程通过；
- `zig build -Dtarget=x86_64-windows`：通过；
- `python3 tools/check_rfc_status.py --offline` 与联网 RFC Editor 检查：通过；
- `zig build compile-check -Dtarget=aarch64-linux-android` 与
  `-Dtarget=aarch64-ios`：通过；只编译对象，不要求移动 SDK；
- `ch02/02`、`ch02/03`、`ch03/05`、`ch03/06`、`ch04/03`、`ch04/04`、
  `ch04/05`、`ch05/01` 在 macOS 以 `UnsupportedPlatform` 正常退出；
- `ch02/04_capture_queue --synthetic` 在 macOS 完整运行。

AI 协作入口现在是 `AGENTS.md` + `doc/ai/collaboration.md`。仓库内只维护课程专属
技能 `.agents/skills/rtc-chapter`；Zig、移植和协议通用工作流分别由全局
`zig-0-17`、`rtc-media-zig-porting`、`rtc-protocol-engineering` 提供，避免
“项目规则、项目技能、全局技能”三份指令漂移。学习路线见
`doc/learning/README.md`，协议基线见 `doc/rfc/`。P0 已完成 TURN channel/437/
事务重放、外部输入 panic 清理和 OpenH264 固定哈希加载边界；当前进入“补齐
教学协议基线和上游候选，再做标准迁移”的阶段。

流媒体/RTC 生产职责归 Rivulet；本仓库现有 RTC 实现按 `teaching-only` 或
`upstream-candidate` 管理。当前没有 Rivulet 构建依赖，也不允许使用本地路径
依赖；下一主任务继续按 [`architecture/rivulet.md`](architecture/rivulet.md) 的
边界先做教学/向量与归属判断，Rivulet 发布可复用包后再锁定 `url + hash`。

可选 GUI 教学工作台已补入 [`architecture/gui.md`](architecture/gui.md) 和
[`roadmap.md`](roadmap.md) 的 `G0-GUI-GATE` 至 `G3-GUI-RTC`。方案借鉴 `nz`
的 native、无 webview、单一模型多视图与依赖闸门；DVUI + SDL3 只是 G0 待验证
候选。2026-12-26 的二次复验证明原始 DVUI URL+hash 可在临时 Git proxy 配置下
冷启动，mac 原生窗口、Windows 交叉编译、Linux 源码交叉编译（仅两项包临时路径
覆盖）、模型一致性、纹理、剪贴板、退出生命周期、640×360@30fps I420 播放和
ReleaseSafe `6.7 MB` 可行。用户手动验证了文件对话框、合法 hex、Pause、pbpaste、
布局以及 CJK 字体、Resume 续播和 resize 抖动三项修复，全部通过。Linux 原始
依赖的 `libxcb`/`libdecor` hash/归档异常、离线重建与依赖策略批准仍需解决，
G0 依赖门禁未通过。
当前没有 GUI 源码、GUI 可执行文件或根 manifest 依赖，默认 `zig build verify`
保持无头；G0 未通过前不进入默认构建或 G1。

完成度口径与支持矩阵以 [`roadmap.md`](roadmap.md) 为准：✅ 只表示模块/课程有
实现和测试证据，不表示完整 RFC 一致性或所有平台原生运行。外部参考仓库有
`Common/`、`ch01`-`ch04`，其中 `ch04` 只枚举音频设备；其余课程是按目录主题
设计的项目原创实现。macOS/Linux/Android/iOS 的能力必须按矩阵分别表述。

公开主线为 <https://github.com/rcrwhyg/rtc-zig>。随书 C++ 源码不内置，统一以
外部仓库 <https://github.com/davidapp/rtcbook> 为参考；本仓库采用 Apache-2.0
或 MIT 双许可。CI 在 Ubuntu、macOS、Windows 上运行 `zig build verify`，并在
Android arm64 / iOS arm64 目标上做纯 Zig 编译检查。

## 换机器继续（macOS）

仓库自带全部代码、文档、向量与脚本；换机器只需要 Git 和 **Zig 0.17.1**，没有
需要重新生成的本地资产，也没有第三方 Zig 依赖。

1. 克隆与版本：

```sh
git clone https://github.com/rcrwhyg/rtc-zig.git
cd rtc-zig
zig version        # 必须输出 0.17.1（仓库根目录的 .zigversion 也是 0.17.1）
git log -1 --oneline
```

官方稳定版可在 <https://ziglang.org/download/> 核对。如果包管理器给出的不是
0.17.1，改用官方 tarball 或版本管理器；把 `zig` 放进 `PATH` 后重新检查。

2. 首次验证：

```sh
zig build verify               # 406/406 + fmt-check + CLI 冒烟
zig build run -- list | grep -c '^  ch'   # 64
zig build -Dtarget=x86_64-windows
```

3. macOS 与 Windows 的已验证差异（平台专用课程退出码为 0）：

| 课程/命令 | macOS 行为 |
|-----------|------------|
| `ch02/02_capture_devices`、`ch02/03_capture_frames` | 打印 `UnsupportedPlatform` 并正常退出；采集后端只有 Media Foundation |
| `ch02/04_capture_queue --synthetic` | **可运行**，合成生产者不依赖摄像头 |
| `ch04/02_audio_devices`、`ch04/03_audio_capture`、`ch05/02_audio_render` | 打印 `UnsupportedPlatform` 并退出；音频设备后端只有 WASAPI |
| `ch03/05_avi_decode`、`ch03/06_avi_playback`、`ch05/01_av_sync` | 打印 `UnsupportedPlatform` 并退出；`ch03/04_avi_player` 的容器解析不受影响 |
| `tools/interop/` | 只保留 harness 源码；默认构建不依赖外部参考源码，也没有 `zig build interop*` 目标 |
| `tools/sctp_auth_vectors.py`、`tools/sctp_vectors.py`、`tools/srtcp_vectors.js` 等 | 需要 Python 3 / Node，任何平台都能跑 |
| VMAF/PESQ/POLQA、OpenSSL 链校验 | 外部工具验收，macOS 用 `brew install ffmpeg openssl`、`pip install pesq numpy`；不是课程运行的前置条件 |

4. 从这里继续：先读 `doc/roadmap.md` 的 `M1`。`P1-X509` 核心已完成：
   IPv4/IPv6 SAN、nameConstraints、basic OCSP、直接/间接 CRL 与 delta CRL
   （CRLNumber、DeltaCRLIndicator、IssuingDistributionPoint、CertificateIssuer、
   reasonCode/removeFromCRL）都有测试并通过 OpenSSL 复核；`ch07/31_crl_indirect`
   已加入课程清单。OCSP 委托 responder/EKU、Nonce（RFC 9654）、HTTP 与
   directoryName constraints 作为独立后续项。`P1-TURN` 核心已完成：通用事务缓存、
   真实 loopback 入站 peer、最小 TLS 1.2 控制连接（C02B/X25519/P256/AES-GCM）
   均已实现；TLS server 通过 OpenSSL `s_client` 互通并由 TURN Allocate over TLS
   测试覆盖。下一主任务切换到 `P1-SCTP`（I-DATA、AUTH 密钥管理、多路径与
   Incoming SSN Reset）；该任务按 Rivulet 边界先标注教学/上游归属，不把本仓库
   扩成第二套生产 SCTP 栈。
- 按 `rtc-protocol-engineering`（若已安装）与 `doc/rfc/README.md` 工作；同步更新
  `doc/rfc/media-security.md`、`doc/rtc/advanced.md`、本文件、课程表和 roadmap。
  任何偏差明确记录，不静默修改。

| 项目 | 状态 |
|------|------|
| Zig 0.17.1 工程、CLI、测试、格式化 | ✅ macOS 406/406 测试通过 |
| `src/common/types.zig`、`bytes.zig` | ✅ |
| `src/common/hex.zig` | ✅ 运行时十六进制编解码 + xxd 布局 |
| `src/common/utf8.zig` | ✅ 严格 RFC 3629 校验、错误原因与字节偏移 |
| `src/common/file.zig` | ✅ 有界前缀读取 |
| `src/common/time.zig` | ✅ 单调/墙钟/NTP、`Stopwatch`、sleep 封装 |
| `src/common/msg_queue.zig` | ✅ 有界队列、`tryPost` 丢帧、关闭语义、计数器 |
| `src/video/format.zig` | ✅ 像素格式、行跨度、帧大小、Rect/Rotation/ScaleMode |
| `src/video/frame.zig` | ✅ 单所有者帧容器、平面视图、时间戳 |
| `src/video/color.zig` | ✅ BT.601/709 limited+full 逐像素矩阵；850 条上游基准一致；BT.709 full 为扩展 |
| `src/video/i420.zig` | ✅ copy/crop/rotate/mirror/point scale |
| `src/video/convert.zig` | ✅ BGR24/BGRA/YUY2 → I420、I420 → RGB24/BGRA |
| `src/video/capture.zig` | ✅ 采集接口、设备列表、I420 回调 |
| `src/video/platform/windows_mf.zig` | ✅ Media Foundation Source Reader 后端 |
| `src/video/platform/stub.zig` | ✅ 其他平台占位后端 |
| `src/video/render_queue.zig` | ✅ 有界队列、丢帧策略、阻塞推入、无漂移的 `Pacer` |
| `src/file/bmp.zig` | ✅ BMP 读（24/32 位）与 24 位写 |
| `src/file/avi.zig` | ✅ RIFF/AVI 解析：`avih`/`strl`/`movi`/`idx1`，帧数回退扫描 |
| `ch02/01_bitmap_viewer` | ✅ 头部信息、四角像素、ASCII 预览、PPM、I420 往返误差 |
| `ch02/02_capture_devices` | ✅ 枚举设备；`--open` 查看协商结果 |
| `ch02/03_capture_frames` | ✅ 采集时长、帧率、驱动 PTS、保存 PPM/I420 |
| `ch02/04_capture_queue` | ✅ 采集 → 有界队列 → 消费；丢帧策略与端到端延迟 |
| `ch03/01_render_queue` | ✅ 源/渲染帧率、丢帧次数、延迟统计 |
| `ch03/04_avi_player` | ✅ 容器信息、关键帧、Annex-B NAL 切分 |
| `ch03/05_avi_decode` | ✅ OpenH264 解码为 I420；250 帧 305 帧/秒 |
| `ch03/06_avi_playback` | ✅ 解码 → 有界队列 → 按帧率消费；丢帧与延迟统计 |
| `src/audio/format.zig`、`frame.zig` | ✅ PCM 采样格式、交错帧几何、单所有者帧 |
| `src/audio/wav.zig` | ✅ WAV 解析与编码；严格校验块对齐/字节率 |
| `src/audio/tone.zig` | ✅ S16/F32 缓冲生成 + 流式 f32 正弦（`StreamTone`） |
| `ch04/01_wav_info` | ✅ 生成 440 Hz → 编码 → 自解析；与 Python `wave` 一致 |
| `src/audio/resample.zig` | ✅ 线性重采样；48k→16k 长度/过零测试 |
| `src/audio/mixer.zig` | ✅ 增益/混音/钳位；削波前统计 |
| `ch05/03_mix_resample` | ✅ 440+660 Hz → 混音 → 16k → 两个 WAV |
| `src/audio/device.zig`、`capture.zig`、`render.zig` | ✅ WASAPI 枚举/采集/渲染；f32 回调 |
| `ch04/02_audio_devices` | ✅ 采集/渲染端点与默认设备 |
| `ch04/03_audio_capture` | ✅ 采集 2 s → f32 WAV；198 包，峰值 1.080 |
| `ch05/02_audio_render` | ✅ 440 Hz；97,056 帧/2 s，0 glitch |
| `src/audio/preprocess.zig` | ✅ AGC（RMS+attack/release+限幅）与 VAD（能量+过零+hangover） |
| `ch04/04_agc_vad` | ✅ 极静→响 0 削波；VAD 51% active，3 次切换 |
| `src/av/sync.zig` | ✅ 音频播放位置、媒体时间戳、wait/present/drop 调度 |
| `ch05/01_av_sync` | ✅ 音频主时钟驱动 AVI；2 分钟 3604 帧 0 丢帧 |
| `src/audio/aec.zig` | ✅ NLMS 回声消除、双讲冻结、有效参考预热 |
| `src/audio/fft.zig` | ✅ 原地 radix-2 FFT/逆变换 |
| `src/audio/ans.zig` | ✅ 512 点 STFT 谱减法、噪声标定与增益平滑 |
| `ch04/05_aec_ans` | ✅ 稳态 ERLE 18.6 dB；双讲 1.03 s；噪声 −18.2 dB |
| `src/file/jpeg.zig` | ✅ baseline 8-bit、4:4:4/4:2:2/4:2:0、RSTn、浮点 IDCT |
| `ch06/02_jpeg_viewer` | ✅ 32×32 4:4:4 与 ffmpeg 逐像素最大差 3 |
| `src/codec/deflate.zig` | ✅ raw/zlib/gzip、fastest/default/best；Python 双向解压 |
| `ch06/01_deflate` | ✅ 64 KiB → 2,166 B（3.30%），往返一致 |
| `src/rtc/sdp.zig` | ✅ 解析/序列化、Offer/Answer 交集、答案生成 |
| `ch07/02_sdp` | ✅ Opus/PCMU/H264 选中，VP8 排除 |
| `src/rtc/stun.zig` | ✅ 头/属性、XOR-MAPPED-ADDRESS、MESSAGE-INTEGRITY、FINGERPRINT、长期密钥 |
| `ch07/03_stun` | ✅ 40 B 请求 / 44 B 响应；`203.0.113.7:54321` |
| `src/rtc/rtp.zig`、`rtcp.zig` | ✅ RTP 头/CSRC/扩展；RTCP SR/SDES/BYE |
| `ch07/04_rtp_rtcp` | ✅ 45 B RTP；76 B RTCP compound |
| `src/rtc/rtcp_fb.zig` | ✅ NACK/PLI/FIR/REMB/TWCC；游程与状态向量块 |
| `ch07/05_rtcp_feedback` | ✅ 4 丢包→1 个 PID/BLP 对；224 B compound |
| `src/rtc/dtls.zig` | ✅ 记录层/握手/PRF/X25519/AES-GCM/Finished |
| `ch07/06_dtls` | ✅ cookie 交换；61 B Finished 记录；篡改必拒 |
| `src/rtc/ice.zig` | ✅ 候选 SDP、foundation、配对/剪枝、状态机、连通性检查、restart、TCP 配对 |
| `ch07/07_ice` | ✅ 4 对（含剪枝），触发解冻，选出 192.0.2.10:5000 |
| `src/rtc/turn.zig` | ✅ Allocate/Refresh/Permission/Bind/Send/Data、ChannelData、nonce、EVEN-PORT、Connect/ConnectionBind |
| `ch07/08_turn` | ✅ 100 B 请求，中继 198.51.100.9:49152，16 B ChannelData |
| `ch07/26_turn_auth` | ✅ 401/438/441/486/442，24 字符 nonce，配额，EVEN-PORT + token |
| `ch07/27_turn_tcp` | ✅ RFC 6062：TCP Allocate、Connect、ConnectionBind、双向字节 |
| `src/rtc/sctp.zig` | ✅ CRC-32c、DATA/SACK/INIT、分片重组、DCEP |
| `ch07/09_sctp` | ✅ 握手、DCEP、丢包 gap SACK、重传、关闭 |
| `ch07/10_udp_link` | ✅ 真实 loopback UDP：STUN（MI+FP）、RTP 丢包/重排、RTCP RR 回传 |
| `ch07/11_dtls_link` | ✅ 真实 UDP：分片 ClientHello、重传定时器、cookie 交换 |
| `ch07/12_srtp` | ✅ DTLS 导出 → SRTP AES-CM/HMAC-SHA1-80，真实 UDP 双向加密与篡改拒绝 |
| `ch07/13_srtcp` | ✅ SRTCP（E/index/tag）、64 包重放窗口、ROC/序列号估算与回绕 |
| `ch07/14_srtp_gcm` | ✅ AES-128-GCM SRTP/SRTCP；RFC 7714 §16/§17 官方向量；E=0 tagging；AES-256-GCM 对照 |
| `ch07/15_dtls_auth` | ✅ ECDSA P-256 ServerKeyExchange 签名与三种篡改拒绝 |
| `ch07/16_dtls_cert` | ✅ 自签名 P-256 X.509、Certificate 消息、证书公钥验证 SKE；OpenSSL 可解析 |
| `ch07/17_dtls_verify` | ✅ CertificateVerify：握手摘要的 ECDSA 签名与错误 transcript/证书拒绝 |
| `ch07/18_srtp_mki` | ✅ 4 B MKI 轮换：AES-CM 与 AEAD 两种布局、错配拒绝、tag 不含 MKI |
| `ch07/19_dtls_chain` | ✅ CA root → leaf：有效期、CA 位、keyUsage、pathLen、SAN、签名、信任锚、CRL |
| `ch07/20_srtp_kdr` | ✅ 非零 KDR：`r = index DIV kdr`、双 interval 缓存、跨边界旧密钥拒绝 |
| `ch07/21_ice_udp` | ✅ 真实 UDP：双方 controlling → 487 → A 改 controlled；USE-CANDIDATE；consent 失效；MI/FP 篡改拒绝 |
| `ch07/22_turn_relay` | ✅ 真实 TURN 中继：Allocate/Refresh、permission/channel、双向媒体、403/401、权限与分配过期 |
| `ch07/23_sctp_runtime` | ✅ cwnd 慢启动/拥塞避免、RTO 回退、快速重传、T3-rtx、RE-CONFIG、FORWARD-TSN |
| `ch07/24_ice_restart` | ✅ 双凭据轮换、generation 1、旧 USERNAME/MI 必拒、角色与 tiebreaker 不变、清单与 consent 重置 |
| `ch07/25_ice_tcp` | ✅ RFC 6544 配对矩阵、active/passive 优先级 2128609279/2124414975、RFC 4571 分帧、真实 loopback TCP |
| `ch07/26_turn_auth` | ✅ 401/438/441/486/442、24 字符 stateless nonce、多用户配额、EVEN-PORT + RESERVATION-TOKEN、确定性 token |
| `ch07/27_turn_tcp` | ✅ RFC 6062：TCP Allocate、Connect、CONNECTION-ID、ConnectionBind、双向原始字节 |
| `ch07/28_sctp_auth` | ✅ RFC 4895：68 B/80 B 签名包、SHA-1/SHA-256、篡改+修 CRC 仍 `bad_hmac`、密钥轮换 |
| `ch07/29_sctp_paths` | ✅ HEARTBEAT/ACK 回显、3 路径 RTT 选主、3 次超时切主、PMTU 1280→1500（6 探针）/1448 封顶 |
| `ch07/30_sctp_reconfig` | ✅ add-streams（16 B）、Outgoing SSN Reset（24 B）、SSN 归零、Last TSN、流上限增长 |
| `src/rtc/congestion.zig` | ✅ 延迟斜率/丢包率、AIMD、TWCC 桥接 |
| `ch08/01_congestion` | ✅ 2→1 Mbit/s 链路；队列 190 ms、丢包 0.4% |
| `src/rtc/pacer.zig` | ✅ 漏桶、突发信用、按速率间隔发送 |
| `src/rtc/jitter_buffer.zig` | ✅ 调度表、迟到/空洞、自适应目标延迟 |
| `ch08/02_jitter_buffer` | ✅ 固定 20 ms vs 自适应 45 ms |
| `src/rtc/recovery.zig` | ✅ NACK 缓存、4+1 XOR FEC |
| `ch08/03_recovery` | ✅ 均匀丢包 FEC 残留 0.2%；突发 FEC 残留 4.0% |
| `src/rtc/pipeline.zig` | ✅ 有界通道、block/drop_oldest/drop_newest |
| `ch09/01_pipeline` | ✅ block 244/240；drop_oldest 延迟 60 ms |
| `ch09/02_topology` | ✅ Mesh/SFU/MCU 带宽与 CPU 对比 |
| `ch09/03_loopback` | ✅ 3 客户端 + 中继的真实 UDP 回环；扇出 2.00x、延迟 0.13–1.0 ms、故意丢包被正确计数 |
| `src/rtc/metrics.zig` | ✅ 直方图分位、会话指标、PSNR/SSIM |
| `ch10/01_metrics` | ✅ 成功 98%/85%，卡顿 2%/20% |
| `ch10/02_quality` | ✅ 噪声 38.19 dB / 0.9605；位移 10.38 dB / 0.2788 |
| `ch10/03_quality_tools` | ✅ 输出 Y4M/WAV 供外部工具：libvmaf 67.73（同素材 99.91）、PESQ 工具链跑通 |
| `src/file/mp4.zig` | ✅ box 树、stts/stsc/stsz/stco/co64/stss → 样本表 |
| `ch06/03_mp4_info` | ✅ 160×120/10 帧 avc1，10 样本、1 关键帧 |
| `src/codec/h264.zig` + `openh264_shim.c` | ✅ 运行时加载 x64 DLL，扁平 C 桥 |
| `third_party/openh264/win64` | ✅ 官方 2.0.0 x64 DLL（上游只有 32 位） |
| `src/common/net.zig`（TCP 收发、分帧） | ✅ Windows 上无连接超时 |
| `src/protocol/hello{,_server,_client}.zig` | ✅ 全部 CS/SC 消息 + 多客户端服务端 |
| `src/protocol/hello_vectors.txt` | ✅ 冻结基准；需要时用外部 `../rtcbook` 手工重生成 |
| `ch01/00_hello_world` … `ch01/04_hello_rtc_client` | ✅ 5 门课程，端到端跑通 |
| 外部 C++ 参考源码 | ✅ 仅链接到 <https://github.com/davidapp/rtcbook>，不内置、不打包 |
| `testdata/rtcbook/` 样本 | ✅ 仅 BMP/AVI 两份 MIT 样本，记录提交/blob/SHA-256 |
| OpenH264 编译头文件与运行库 | ✅ 官方 v2.0.0，`third_party/openh264/`，BSD-2-Clause |
| `tools/interop/` | ✅ C++ 编解码基准 harness（无需 MSVC） |
| `tools/interop/hello_live`、`hello_server`、`hello_stress`、`run_live.sh` | ✅ 双向活体互通 + 6 类异常/并发流量，全部通过 |
| `tools/riff_dump.py` | ✅ 独立的 RIFF 递归打印器，用于校对 AVI 解析 |

AVI 样本实测（`testdata/rtcbook/ch03/04_AVIPlayer/example.avi`）：829,208 字节、640×360、33333 µs/帧、901 视频帧 + 1435 音频 chunk、关键帧 0/250/500/750、`movi` 基址 9980，帧数据全部来自 `idx1`，与 `tools/riff_dump.py` 及临时 Python 校验一致。

采集实测（HP Wide Vision HD Camera）：请求 640×480@30，协商到 640×360@30、驱动格式 BGRA；3 秒收 28 帧（驱动 PTS 也约 9 fps，暗光降帧），每帧 I420 345,600 字节；保存的 PPM 与原始 I420 均已核对大小。

采集闭环实测（合成 60 fps 源 → 30 fps 消费、容量 2、每帧 50 ms、3 秒）：`oldest` 丢 132 帧后延迟 29.7/32.9/47.4 ms；`newest` 同样丢 132 帧但延迟 52.4/121.5/129.2 ms。摄像头 9 fps 源配合 200 ms 消费端，丢 8 帧、延迟 61.8/159.1/187.9 ms，不随运行时间增长。

H.264 解码实测（`example.avi`，640×360，从关键帧 0 开始 250 帧）：250 个访问单元 → 250 张 I420，3 帧在 `flush` 时补出，0 错误，820 ms（305 帧/秒）。保存的 PPM 已人工核对为真实图像。

AVI 播放实测（60 帧，30/30 fps）：60 提交、60 解码、0 丢帧、60 渲染，2044 ms，延迟 0.0/0.5/28.8 ms。消费端每帧增加 50 ms、容量 2 时，120 帧中丢 56、渲染 64，延迟 0.0/54.9/93.0 ms。`--decode-fps 0` 尽快解码时，120 帧只显示 11 帧，说明“解码快”不等于“播放”。

WAV 实测：默认生成 440 Hz、0.5 振幅、48 kHz 立体声 S16，1 秒 = 192,000 字节数据；峰值 0.500（-6.0 dBFS），RMS 0.354（-9.0 dBFS），与 `0.5/sqrt(2)` 一致。Python `wave` 读取为 2 ch / 48000 Hz / 16 bit / 48000 帧。F32 单声道 16 kHz 也已往返验证。

混音/重采样实测：440+660 Hz、gain 1/1、振幅 0.5，混音峰值 0.953、RMS 0.500（两路不相关信号按功率相加，`sqrt(0.354²+0.354²)=0.500`）；48k→16k 后峰值/RMS 不变，Python 统计过零次数两边都是 1319。gain 1.5/1.5、振幅 0.8 时峰值 2.287，45,760 个样本被钳位。

WASAPI 实测：采集设备 f32/48 kHz/2 ch，引擎周期 480 帧（10 ms），缓冲 1056 帧；2 秒录音得到 95,040 帧、198 个包，QPC 跨度 1.970 s，峰值 1.080、RMS 0.174（float32 可超满刻度）。渲染 2 秒写入 97,056 帧（2.022 s），131 次回调，0 glitch。`SetEventHandle` 在本机返回 `E_ACCESSDENIED`，后端改用 1 ms 轮询。

音画同步实测（`example.avi` 640×360@30 + Realtek 扬声器 48 kHz f32，缓冲 1056 帧）：60 帧 2 s 全部呈现、0 丢帧，偏差 min -3.3 / avg 7.7 / max 33.3 ms。901 帧 × 4 遍 120.1 s：3604 呈现、0 调度丢弃、0 队列丢弃，偏差 min -5.0 / avg 7.9 / max 35.0 ms；音频设备时钟相对单调时钟漂移 -11.5 ms（min -14.8 / max 6.8），视频紧跟音频，偏差不发散。`--late-drop-ms 1 --tolerance-ms 0` 时 100 帧丢 94、呈现 6，丢帧路径可观测。

AEC/ANS 实测（`ch04/05_aec_ans`，48 kHz 单声道 f32，5 s）：回声路径为 80 样本延迟/0.6 增益 + 37 样本反射/−0.25 增益，256 taps NLMS 在双讲前稳态 **ERLE 18.6 dB**；3.0–4.0 s 近端 440 Hz 使双讲冻结 49,628 样本（1.03 s），近端 RMS mic 0.1815 / AEC 0.1529 / ANS 0.1489；最后 0.5 s 噪声尾部从 AEC 0.01160 降到 ANS 0.00143（**18.2 dB**）。四个 32-bit float WAV 可直接用 Audacity/sox 对照。

JPEG/MP4 实测：`file/jpeg.zig` 对 ffmpeg 生成的 32×32 4:4:4 样本解码，与 ffmpeg RGB 输出逐像素最大差 **3**；4:2:0 纯红 16×16 平均 (254,0,0)。`file/mp4.zig` 对 160×120、10 帧的 `avc1` 样本输出 10 个样本、1 个关键帧、每个样本 1024 时间单位，所有 `offset + size` 都在 5,389 字节文件内。测试样本在 `testdata/jpeg`、`testdata/mp4`。

Deflate 实测（`ch06/01_deflate`，64 KiB 重复文本）：zlib default **2,166 B（3.30%）**，gzip best **2,174 B（3.32%）**，往返逐字节一致；Python `zlib.decompress` 能解 Zig 输出，Zig 也能解 Python 生成的 176,890 B 纯文本（zlib 5,776 B / gzip 5,788 B）。压缩位流不保证与 zlib 逐字节相同。

SDP/STUN/RTP 实测：`ch07/02_sdp` 从双媒体 Offer 中选中 Opus、PCMU、H264，正确排除未声明的 VP8；答案端口 5004/5006，`mid` 与 `rtcp-mux` 保留。`ch07/03_stun` 的 Binding Request 40 B、Success Response 44 B，XOR-MAPPED-ADDRESS 解回 `203.0.113.7:54321`（端口 `0xD431` XOR `0x2112`）。`ch07/04_rtp_rtcp` 的 RTP 包 45 B（2 CSRC + 4 B 扩展），RTCP compound 76 B（SR 52 + SDES 24），报告块/前向丢失/CNAME 均解回。

RTCP 反馈实测（`ch07/05_rtcp_feedback`）：4 个丢包（1004/1005/1007/1018）压成 **1 个 PID/BLP 对**（PID 1004、BLP `0x2005`），NACK 16 B；PLI 12 B；FIR 28 B（2 个目标）；REMB 28 B（1.2 Mbit/s = 150000<<3，指数 3）；TWCC 88 B 承载 60 个包（5 丢、55 收，1.46 B/包，末包相对参考时间 +154.000 ms）。7 个包组成 **224 B** compound，逐包分类与解回一致。TWCC 的 chunk 编码器对短混合窗口用状态向量、对长游程用游程块，解析器两种都接受。

DTLS 实测（`ch07/06_dtls`，全部本地）：ClientHello#0 记录 98 B（握手 85 B）、HelloVerifyRequest 44 B（cookie 16 B）、带 cookie 的 ClientHello#1 114 B、ServerHello 82 B（套件 0xC02B）。两端 X25519 派生的 pre-master 一致；master secret 经 Python `hmac`/`hashlib` 独立算出的向量逐字节相同；AES-128-GCM 记录与 Node `crypto` 的密文/标签逐字节相同。Finished 记录 61 B（13 B 头 + 8 B 显式 nonce + 24 B 握手 + 16 B tag），解密后 `verify_data` 一致，翻转 1 bit 返回 `AuthenticationFailed`。

ICE 实测（`ch07/07_ice`）：本地 4 个候选（host UDP 双组件、srflx、TCP）、远端 4 个。配对后剪掉 srflx 冗余对，剩 4 对：host/udp c1（9151314442783293438）、host/udp c2（冻结）、host/tcp c1（9079257948223439358）、host/udp→relay（72057594004373503）。首个检查成功并发送 USE-CANDIDATE，触发同 foundation 的 c2 解冻；TCP 与 relay 按模拟策略失败。最终选中 `192.0.2.10:5000`。Binding Request 88 B（USERNAME/PRIORITY/ICE-CONTROLLING/USE-CANDIDATE/MI/FP），Response 64 B。

TURN 实测（`ch07/08_turn`）：长期密钥 `MD5("alice:example.org:secret")`；Allocate 请求 **100 B**、响应 **72 B**（XOR-RELAYED-ADDRESS `198.51.100.9:49152`、LIFETIME 600）；Refresh 100/52 B；CreatePermission 116 B（2 个 peer）；ChannelBind 112 B（channel `0x4001`）；ChannelData **16 B** 承载 10 B 负载；Send/Data indication 各 112 B；错误密钥返回 `IntegrityMismatch`。

SCTP 实测（`ch07/09_sctp`）：INIT/INIT-ACK 各 52 B（tag `0xa1a1a1a1` / `0xb2b2b2b2`，流 16/16，初始 TSN 1000/2000），COOKIE ECHO 52 B（cookie 34 B），COOKIE ACK 16 B。DCEP OPEN（22 B，label "chat"）→ ACK；有序消息 "hello sctp"；丢掉 TSN 1002 后，SACK 为 cumulative 1001 + gap 2..2（32 B），确认 3 个 chunk、剩 1 个，重传 32 B 后 "one"/"two" 按序投递，最终 SACK cumulative 1003 无 gap。关闭三包 20/16/16 B。CRC-32c 检查值 `0xE3069283`，示例包为 `0x8404668F`。

拥塞控制实测（`ch08/01_congestion`，2 Mbit/s → 1 Mbit/s @8 s）：delay+loss 控制器最大队列 **189.6 ms**、丢包 **0.4%**、末段目标 **1041 kbit/s**；只看丢包的控制器最大队列 **387.6 ms**、丢包 **7.2%**、末段目标 943 kbit/s。延迟信号在队列涨到 33 ms 时给出 78.7 ms/s 的正斜率，先于丢包触发降速。

抖动缓存实测（`ch08/02_jitter_buffer`，300 帧、丢 5%、抖动 0-44 ms）：固定 20 ms 投递 228 帧、迟到 146、空洞 91、平均延迟 40.0 ms；自适应收敛到 45 ms，投递 284 帧、迟到 3、空洞 34、平均延迟 59.2 ms。

错误恢复实测（`ch08/03_recovery`，1000 包）：均匀 5% 丢包时 FEC 残留 **0.2%**（开销 25%）；突发 5 连丢时 FEC 残留 **4.0%**，而 NACK 全部恢复但多 50 ms 与 5% 反向流量。

流水线实测（`ch09/01_pipeline`，60 fps 生产、20 fps 消费、4 槽）：block 接受 244/尝试 721、无丢包，延迟 p50/p95 190/200 ms；drop_oldest 接受 721、丢 477，延迟 60/65 ms；drop_newest 保留旧帧，延迟与 block 相同（190/200 ms）但丢了 477 帧。拓扑（`ch09/02_topology`，1.5 Mbit/s）：8 人时 mesh 每客户端上行 10.5 Mbit/s、SFU 服务器 84 Mbit/s、MCU 24 Mbit/s + 16 个编解码单元；4 Mbit/s 上行下 mesh 最多 2 个远端（3 人）。真实回环（`ch09/03_loopback`，3 客户端 + SFU 式中继）：入口 60 包/10,320 B、出口 119 包/20,468 B（扇出 2.00x），逐对延迟 0.13–1.0 ms，故意丢弃 1 次转发后接收端 `lost=1`。

指标与画质实测（`ch10/01_metrics`、`ch10/02_quality`）：好会话成功率 98%、加入 p50/p95 300/400 ms、卡顿 2.0%、投递 99.4%、1200 kbit/s；差会话 85%、1900/2800 ms、20.0%、83.3%、600 kbit/s。64×64 灰度图上：噪声 ±5 → 38.19 dB / SSIM 0.9605；平移 1 px → 10.38 dB / 0.2788；3×3 模糊 → 26.44 dB / 0.9506；减半亮度 → 10.03 dB / 0.6895。

## 下一步做什么

**音视频同步项目模块已完成**

1. `av/sync.zig`：`AudioClock` 把设备写入帧数换算为播放位置；`Scheduler` 决定 `wait` / `present` / `drop`。
2. `ch05/01_av_sync`：先解码首帧再启动主时钟，解码线程由阻塞队列反压；2 分钟实测偏差不发散。
3. 无音频设备或 `--no-audio` 时退化为单调时钟，课程仍可运行。

**BT.709 颜色矩阵已补齐，并完成 exact 修复（2026-10-25）**

1. `video/color.zig` 新增 `Matrix.bt709_full`、BT.709 limited/full 的 RGB→YUV，以及统一入口 `rgbToYuvFor`。
2. `bt709_full` 与 RGB→YUV BT.709 是扩展；上游只实现了 BT.709 limited 的 YUV→RGB。
3. 新增 `bt601_exact` / `bt709_exact`：20 位定点、实数标准矩阵，`bt709_exact` 把蓝色系数从 2.0 修正到 2.112；exact 往返误差 ≤1 级。legacy `bt709_limited` 不变，850 条上游基准仍逐字节一致。
4. `src/video/color_exact_vectors.txt`：1372 条独立向量（4 组 × 343），由 `tools/color_exact_vectors.py` 生成，测试断言逐字节一致。
5. `convert.zig` 的默认路径仍是 `bt601_limited`，exact 需要显式选择，避免静默改变课程输出。

**AEC/ANS 项目实验已完成**

1. `audio/aec.zig`：项目自选 NLMS + 双讲冻结；`audio/fft.zig` + `audio/ans.zig`：项目自选 512 点 STFT 谱减法。二者不是书中算法复现。
2. `ch04/05_aec_ans`：合成回声/噪声、四个 WAV、ERLE 与噪声抑制统计。
3. ANS 需要纯噪声标定段；AEC 只处理单通道线性回声，限制见 `doc/rtc/audio.md` 5.6。

**目录第 6 章主题的项目课程清单**

1. `codec/deflate.zig`：raw/zlib/gzip，Python 双向解压；`ch06/01_deflate`。
2. `file/jpeg.zig`：baseline 4:4:4/4:2:2/4:2:0；`ch06/02_jpeg_viewer`。
3. `file/mp4.zig`：box 树 + 样本表；`ch06/03_mp4_info`。

**目录第 7 章主题的项目实现清单**

1. `rtc/sdp.zig` + `ch07/02_sdp`：解析、答案生成、Offer/Answer 交集。
2. `rtc/stun.zig` + `ch07/03_stun`：Binding、XOR-MAPPED-ADDRESS。
3. `rtc/rtp.zig` + `rtcp.zig` + `ch07/04_rtp_rtcp`：RTP 头/扩展、RTCP SR/SDES/BYE。
4. `rtc/rtcp_fb.zig` + `ch07/05_rtcp_feedback`：NACK、PLI、FIR、REMB、TWCC（含游程与状态向量块）。
5. `rtc/dtls.zig` + `ch07/06_dtls`：记录层、握手帧、cookie 交换、X25519、P_SHA256、AES-GCM、Finished。
6. `rtc/ice.zig` + `ch07/07_ice`：候选/foundation/配对、剪枝、解冻、提名、带完整性的连通性检查。
7. `rtc/turn.zig` + `ch07/08_turn`：Allocate/Refresh/Permission/Bind/指示与 ChannelData。
8. `rtc/sctp.zig` + `ch07/09_sctp`：CRC-32c、DATA/SACK/INIT、分片重组、DCEP 与重传演示。
9. `common/net.zig` 的 UDP 数据报辅助 + `rtc/rtcp.zig` 的 Receiver Report + `ch07/10_udp_link`：真实 loopback UDP 上完成 STUN 绑定、RTP 丢包/重排统计与 RTCP RR 回传。
10. `rtc/dtls.zig` 的握手分片重组、重传定时器 + `ch07/11_dtls_link`：真实 UDP 上完成分片 ClientHello、超时重传与 cookie 交换。
11. `rtc/srtp.zig` + `ch07/12_srtp`：RFC 5764 导出（60 B）、RFC 3711 KDF/AES-CM，真实 UDP 上双向 SRTP 与篡改拒绝；KDF 与 keystream 用 RFC 附录 B 向量验证。
12. `rtc/srtp.zig` 的 SRTCP（label 0x03/0x04/0x05、E 标志、31 位索引）+ 重放窗口 + ROC 估算；`ch07/13_srtcp` 在 UDP 上重放同一包并验证索引 1 继续被接受；Node 向量逐字节比对。
13. RFC 7714 `AEAD_AES_128_GCM`：12 B salt、16 B tag、SRTP/SRTCP 分别的 nonce/AAD；官方 §16/§17 向量逐字节一致；`ch07/14_srtp_gcm` 在 UDP 上覆盖 E=1/E=0 与篡改拒绝。
14. `rtc/dtls.zig` 的 ServerKeyExchange + ECDSA P-256/SHA-256 签名与验证（DER），`ch07/15_dtls_auth` 覆盖正确签名与 random/params/key 三种篡改。
15. `rtc/x509.zig` + `dtls.buildCertificateMessage`：自签名 P-256 证书的 DER 生成/解析/自签名验证，`ch07/16_dtls_cert` 用证书提取的公钥验证 SKE；OpenSSL 可解析生成的证书。
16. `dtls.buildCertificateVerify` + `ch07/17_dtls_verify`：对握手 transcript 的 SHA-256 摘要签名/验证，错误 transcript 或证书均被拒。
17. AES-256-GCM（profile 0x0008）：32 B key、12 B salt、88 B 导出、AES-256-CM KDF；RFC 7714 §16.2/§17.2/§17.4 向量逐字节一致，Node 向量交叉验证 256 位 KDF。
18. `rtc/srtp.zig` 的 MKI（`Context.mki` / `RtcpContext.mki` / `GcmContext.mki`）：AES-CM 用 `[RTP | MKI | tag]`，AEAD 用 `[RTP | ciphertext‖tag | MKI]`；`ch07/18_srtp_mki` 在 UDP 上完成轮换与三类拒绝，并证明 MKI 不在认证范围内。
19. `rtc/x509.zig` 的 issuer/validity/basicConstraints/keyUsage/SAN 解析、`validateChain`、`parseCrl`/`buildCrl`；`ch07/19_dtls_chain` 覆盖正向链与八种拒绝，OpenSSL 复核一致。
20. `rtc/srtp.zig` 的非零 KDR（`rateIndex` / `KeySchedule` / `SrtcpKeySchedule`）与 Node 独立向量；`ch07/20_srtp_kdr` 展示跨边界换钥、缓存与拒绝。
21. `rtc/ice.zig` 的角色冲突（`resolveRoleConflict` / 487）与 consent（RFC 7675）；`ch07/21_ice_udp` 在真实 UDP 上完成冲突、重试、提名、同意与篡改拒绝。
22. `rtc/turn_server.zig` 的 TURN 中继状态机（Allocate/Refresh、permission 300 s、channel 600 s、过期）与 `ch07/22_turn_relay`：真实 UDP 双向媒体、403/401、权限与分配过期。
23. `rtc/sctp.zig` 的 FORWARD-TSN 与 RE-CONFIG 编解码、`rtc/sctp_runtime.zig` 的拥塞/RTO/重传队列；`ch07/23_sctp_runtime` 覆盖 cwnd、快速重传、超时、SSN 重置与部分可靠。
24. `rtc/ice.zig` 的 ICE restart（`Session`：新 ufrag + 新 password、generation、清单/consent 重置、角色保留）与 `ch07/24_ice_restart`。
25. `rtc/ice.zig` 的 RFC 6544 TCP 配对（active/passive、so/so）、被动侧剪枝、`net.zig` 的 RFC 4571 分帧；`ch07/25_ice_tcp` 在真实 loopback TCP 上完成 STUN 检查。
26. `rtc/turn.zig` 的 stateless nonce（24 字符 hex，HMAC 截断）、EVEN-PORT/RESERVATION-TOKEN、Connect/ConnectionBind/ConnectionAttempt 编解码；`rtc/turn_server.zig` 的多用户密钥、401/438/441/486/442、配额、偶数端口预留、RFC 6062 连接状态机；`ch07/26_turn_auth`、`ch07/27_turn_tcp`。
27. `rtc/sctp.zig` 的 AUTH chunk（RFC 4895）、Keyring、HEARTBEAT-ACK、add-streams；`rtc/sctp_runtime.zig` 的 `PathMtu`、`Path`/`PathSet`、`applyOutgoingReset`/流上限；`ch07/28_sctp_auth`、`ch07/29_sctp_paths`、`ch07/30_sctp_reconfig`。MAC 用 `tools/sctp_auth_vectors.py` 独立复算。

**目录第 7 章主题的项目课程主线已可运行**。运行时已补齐：ICE 的 UDP/角色冲突/consent/restart/TCP 候选、TURN 中继/认证/配额/EVEN-PORT/TCP allocation/事务缓存/入站 TCP peer/最小 TLS 1.2 控制连接、SCTP 拥塞控制/重传定时器/流复位/FORWARD-TSN/AUTH/多路径/PMTU/add-streams，以及 X.509 IPv4/IPv6 SAN、nameConstraints、basic OCSP、间接 CRL 与 delta CRL。当前仍需补齐 SCTP I-DATA/AUTH 密钥管理/Incoming SSN Reset、OCSP 委托 responder/Nonce/HTTP，以及 TLS 1.3 等完整 TLS 能力。

**目录第 9-10 章主题的项目课程已可运行**

1. `pipeline.zig`：同步有界通道与三种丢弃策略；`ch09/01_pipeline` 对比背压与新鲜度。
2. `ch09/02_topology`：Mesh/SFU/MCU 的客户端上行、服务器带宽与 CPU 代理。
3. `metrics.zig`：直方图分位、会话成功率/卡顿/投递/码率、PSNR/SSIM；`ch10/01_metrics`、`ch10/02_quality`。
4. `ch09/03_loopback`：3 客户端 + SFU 式中继的真实 UDP 回环；扇出 2.00x、逐对延迟 0.13–1.0 ms、故意丢包被正确计数。
5. 未做：VMAF、音频质量（PESQ/POLQA）、自适应弱网策略模块、完整 SFU（SSRC 重写/选择性转发）。VMAF/PESQ/POLQA 改为外部工具验收（`ch10/03_quality_tools` + [`quality-external.md`](rtc/quality-external.md)）。

**下一阶段：基线补齐与标准迁移**

本轮已完成基线稳定化：Zig 0.17.1、macOS 修复与验证、AI 协作重构、学习路线、
RFC 索引、状态文档校准和 P0 协议加固。后续工作按 [`roadmap.md`](roadmap.md)
的稳定 ID 执行：

1. `M1` 补齐当前协议基线：`P1-X509` → `P1-TURN` → `P1-SCTP` → `P1-SRTP` →
   `P1-ICE` → `P1-RTCP`；
2. `M2` 先确认 `P0-WIN`，再做 `P1-MAC`（AVFoundation/CoreAudio）和 `P2-LINUX`
   （V4L2/ALSA）；Android/iOS 保持 `P3-MOBILE` 编译门禁与接口设计；
3. `M3` 处理 Zig 0.17 债务、模块拆分、OOM/fuzz 和外部互操作；
4. `M4` 再逐项迁移 SDP/STUN/TURN/SCTP/DTLS 1.3 标准，保留旧基线测试；
5. `M5` 最后扩展 Opus/fMP4/真实 SFU 子集和质量门禁。

`R0-RIVULET` 已完成强参考边界；`R1-RIVULET-PKG` 正在等待 Rivulet 发布独立包，
在它满足发布门槛前不向 `build.zig.zon` 添加依赖。

GUI 是独立轨道：`G0-GUI-GATE` 二次复验已经完成，但门禁未通过；在第三方构建依赖
策略、可复现获取和 Linux/IME/文件对话框验证解决前停在 G0，不进入 `G1-GUI-BUFFER`。

## 换机器怎么接上

```sh
git clone https://github.com/rcrwhyg/rtc-zig.git
cd rtc-zig
zig version                  # 必须是 0.17.1，见 .zigversion
zig build verify             # 406/406 + fmt-check + CLI 冒烟
zig build run -- list        # 应列出 64 门课程
```

然后把 **`rtc-zig` 目录本身**作为编辑器工作区根目录（不是它的父目录），否则 `AGENTS.md` 与项目专属的 `.agents/skills/rtc-chapter` 不会生效。

需要源码或样本时，把 <https://github.com/davidapp/rtcbook> 单独克隆到
`../rtcbook`，不要复制进本仓库。路径映射和手工互通方式见
[`rtcbook/external-reference.md`](rtcbook/external-reference.md)。

## 停止前检查清单

1. `zig build verify` 全部通过
2. 平台改动在当前主机验证，并尽可能交叉编译另一个目标
3. 更新本文件的当前状态、验证结果、未完成项和风险
4. 若改了阶段或协议支持，同步 `doc/roadmap.md`、`doc/rtcbook/chapter-map.md` 与
   `doc/rfc/`
5. 只有用户明确要求时才 commit/push；否则记录最新提交和工作区未提交改动

## 已知未解决的问题

| 问题 | 影响 | 记录位置 |
|------|------|----------|
| 上游颜色矩阵、UTF-8、`DReadBuffer`、`m_gCounter` 等缺陷 | 颜色 exact 路径与发送队列已修复；UTF-8/边界/ID 初值保持有意的安全偏差 | [`doc/rtcbook/reference-defects.md`](rtcbook/reference-defects.md) |
| AEC 只做单通道线性 NLMS | 无延迟估计/非线性回声/多通道；只验证合成 FIR 路径 | `doc/rtc/audio.md` 5.6 |
| ANS 需要纯噪声标定段 | 没有 VAD/最小统计；真实场景需先验噪声 | `doc/rtc/audio.md` 5.6 |
| ANS 输出延迟 512 样本 | 首帧前 256 样本淡入；比较输入/输出时需对齐 | `doc/rtc/audio.md` 5.6 |
| JPEG 只支持 baseline | 渐进式/算术编码/CMYK/12-bit 返回 `error.Unsupported` | `src/file/jpeg.zig` 顶部 |
| MP4 只支持非分片文件 | `moof`/fMP4 未实现 | `src/file/mp4.zig` 顶部 |
| DEFLATE 压缩结果不与 zlib 逐字节相同 | 位流允许不同块划分；以互相解压验证 | `doc/rtc/advanced.md` 1.1 |
| STUN/TURN 已支持长期凭据、nonce 生命周期、多用户、Allocate 重放与通用事务缓存 | 非长期凭据机制与 SASLprep 未实现；40 秒缓存仅驻留单个 Server 实例，重启后会丢失 | `src/rtc/stun.zig` 顶部、`src/rtc/turn_server.zig` 顶部 |
| ICE 已支持真实 UDP、角色冲突、consent、restart 与 TCP 候选 | TURN 候选的自动收集与常驻事件循环未做；检查仍由课程脚本驱动 | `src/rtc/ice.zig` 顶部 |
| TURN 已支持 UDP 中继、认证/配额、EVEN-PORT、TCP allocation、事务缓存、入站 peer 与最小 TLS 1.2 控制连接 | TLS 1.2 仅 C02B/X25519/P256 教学配置，无恢复/重协商/ALPN/客户端证书/TLS 1.3；权限按 IP 存储 | `src/rtc/turn_server.zig`、`src/rtc/tls_server.zig` 顶部 |
| 重复 Allocate 与 channel 范围已对齐 RFC 8656/RFC 7983 | 同事务重传精确重放原成功响应；不同事务返回 437；channel 仅允许 `0x4000..0x4FFF`，`0x5000..0xFFFF` 拒绝 | `src/rtc/turn.zig`、`src/rtc/turn_server.zig` |
| SCTP 已有发送端运行时 | 单路径、无 I-DATA；AUTH 只支持预共享密钥（HMAC ID 0 密钥管理未处理）；PMTU 用二分探针而非 ICMP | `src/rtc/sctp_runtime.zig` 顶部 |
| SCTP 已实现流复位与 FORWARD-TSN | 只做 OUT-REQ/RESP；IN-REQ 只编解码，SSN/TSN 重置与增加流已在运行时提供 | `src/rtc/sctp.zig` 顶部 |
| 拥塞控制是简化版 | 窗口斜率而非 GCC 趋势线；无 BBR/启动/排空状态 | `src/rtc/congestion.zig` 顶部 |
| 抖动缓存用到达时间而非 RTP 时间戳 | 调度表以最小到达偏移为基准 | `src/rtc/jitter_buffer.zig` 顶部 |
| FEC 只有 4+1 XOR | 无自适应码率/矩阵码；突发多丢无法恢复 | `src/rtc/recovery.zig` 顶部 |
| 流水线是同步模型 | 无线程/锁；背压由调用方显式重试 | `src/rtc/pipeline.zig` 顶部 |
| Rivulet 仍处于开发/发布准备阶段 | 当前只能作为强参考，不能冒充可复现的强依赖 | `doc/architecture/rivulet.md` |
| 指标课程用合成数据 | 非真实抓包/端到端；VMAF/PESQ/POLQA 改为外部工具验收（[`quality-external.md`](rtc/quality-external.md)），不自研 | `src/rtc/metrics.zig` 顶部 |
| SSIM 用 8×8 均匀块 | 不是 ffmpeg 的 11×11 高斯；跨工具数值不可直接比 | `src/rtc/metrics.zig` 顶部 |
| DTLS 证书链已支持有效期/CA 位/keyUsage/pathLen/SAN/nameConstraints/CRL/OCSP basic | nameConstraints 支持 dNS/URI/iPAddress 和 IPv4/IPv6；OCSP 支持 CertID/状态/时间/签发者签名；CRL 支持间接与 delta/removeFromCRL；未做委托 responder EKU、Nonce 与 HTTP、directoryName constraints；名字链仍按 CN 比较 | `src/rtc/x509.zig` 顶部 |
| SRTP/SRTCP 支持 AES-CM/HMAC-SHA1、AES-128/256-GCM、MKI 与非零 KDR | MKI 在 AEAD 档位于 GCM tag 之后；KDR 需调用方把 `keysFor(index)` 放进 `Context`（未自动集成）；AES-f8 未实现 | `src/rtc/srtp.zig` 顶部 |
| RTCP 反馈的 RFC 8888 CCFB（FMT=11）未实现 | WebRTC 部署的 TWCC 已覆盖；按 SSRC 的 CCFB 未做 | `src/rtc/rtcp_fb.zig` 顶部 |
| 活体互通用的是控制台客户端/服务端，不是原 WTL 程序 | GUI 交互层目前缺失，已排入可选 `G0-G3`；G0 完成前无可运行 GUI | `doc/rtcbook/hello-protocol.md` 10.1、`doc/architecture/gui.md` |
| 上游 `DTCPServer` 的 `m_gCounter` 未初始化 | 首次分配的 ID 是栈上残留值 | `doc/rtcbook/hello-protocol.md` 10.4 |
| 写已关闭对端时 Zig 0.17 打印 `error.Unexpected` 栈 | 日志噪音，行为正确 | `doc/rtcbook/hello-protocol.md` 10.4 |
| AVI 课程已可解码 | `ch03/05_avi_decode` 输出 I420/PPM；显示顺序重排未处理 | `doc/rtc/video.md` 第 7 节 |
| Zig 0.17 Windows 后端无连接超时、跨线程 `shutdown` 不安全 | 客户端保持同步、服务端 `stop` 等待对端断开 | `doc/zig/0.17-notes.md` 第 15 节 |
| 服务端发送队列是实例级而非进程级全局注册表 | 已实现有界 FIFO（500）与发送线程，满时丢新帧；与上游的差异只剩全局注册表 | `doc/rtcbook/chapter-map.md` 1.4 节 |
| `ToHexList` 末尾多一个空行（C++ 行为） | 默认不复制；`legacy_trailing_newline = true` 可复原 | `doc/rtcbook/chapter-map.md` 第 1 章 |
| UTF-8 校验比 `DUTF8::isUTF8` 严格 | 上游接受的 5/6 字节形式在这里被判为非法 | `doc/rtcbook/chapter-map.md` 第 1 章 |
| 未实现 GBK 码表 | 无法在本工具里解释 GBK 文本 | `doc/rtc/foundations.md` 2.1 |
| 采集后端只有 Windows | Linux/macOS 返回 `error.UnsupportedPlatform` | `doc/rtcbook/chapter-map.md` 第 2 章 |
| 采集输出固定 I420 | NV12 设备需要多一次转换 | `doc/rtc/video.md` 第 6 节 |
| 采集课程不渲染窗口 | 只输出帧率与 PPM/I420 | `doc/rtcbook/chapter-map.md` 第 2 章 |
| 上游只有 32 位 OpenH264 DLL | x64 CLI 加载会报 193，已下载官方 x64 构建 | `third_party/openh264/README.md` |
| 播放不处理显示顺序重排 | B 帧按解码输出顺序消费 | `doc/rtc/video.md` 第 7 节 |
| Zig 0.17 工程债务 | 10 处 `std.fmt.allocPrint`、Windows 系统库未显式关闭 pkg-config、WASAPI `shared_error` 全局状态、stub `unreachable`、多个协议文件超过 1200 行 | `roadmap.md` `M3`、`P2-ZIGAPI`、`P2-MODULES` |
| 外部字节解析器缺少 OOM/fuzz 门禁 | 未系统使用 `std.testing.checkAllAllocationFailures`，尚未建立 property/fuzz 与定期外部互通任务 | `roadmap.md` `M3`、`P2-ALLOC`、`P2-INTEROP` |
| Hello 服务端停止语义可能阻塞 | 0.17 Windows 后端限制下，`stop` 等待客户端断开；缺少可取消关闭路径 | `src/protocol/hello_server.zig` 顶部、`roadmap.md` `P2-RUNTIME` |
