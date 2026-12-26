# RTC 学习路线

本文是学习导航，不重复知识正文。每个阶段都给出阅读材料、源码入口、可运行
课程和退出标准；知识细节留在 `doc/rtc/`，实现映射留在
`doc/rtcbook/chapter-map.md`，协议基线留在 `doc/rfc/`。

## 阶段 0：环境与协作

- 阅读：`doc/setup.md`、`doc/zig/build-and-test.md`、`doc/ai/collaboration.md`、
  `doc/architecture/rivulet.md`、`doc/architecture/gui.md`
- 目标：确认 Zig `0.17.1`，理解项目分层、验证命令和交接格式。
- 边界：Rivulet 是生产实现与强参考；本仓库保留有界教学实现、向量和实验。
- GUI：可选教学工作台按 G0-G3 推进；当前先用 CLI 学习，GUI 不替代模型测试。
- 平台边界：本地 `verify` 只运行当前主机；GitHub Actions 负责 Linux/Windows/
  macOS 原生验证，并对 Android/iOS 纯 Zig 核心做编译检查。
- 验收：

```sh
zig version
zig build verify
```

## 阶段 1：信息、字节与 TCP

- 阅读：`doc/rtc/foundations.md`、`doc/rtcbook/hello-protocol.md`
- 源码：`src/common/`、`src/protocol/`
- 课程：`ch01/00_hello_world` 到 `ch01/04_hello_rtc_client`
- 重点：端序、有界解析、UTF-8、显式分配器、`std.Io.net` 与协议分帧。
- 退出标准：能解释 HelloRTC 的精确字节布局，并运行双向本地互通。

## 阶段 2：图像、I420、采集与视频队列

- 阅读：`doc/rtc/video.md`
- 源码：`src/video/`、`src/chapters/ch02/`、`src/chapters/ch03/`
- 课程：`ch02/01_bitmap_viewer`、`ch02/04_capture_queue --synthetic`、
  `ch03/01_render_queue`、`ch03/04_avi_player`
- 重点：像素格式、stride、色彩矩阵、I420 几何、有界队列与延迟统计。
- 退出标准：能区分 exact 与 legacy 颜色矩阵，并解释采集和渲染间的背压。

## 阶段 3：PCM、音频处理与 A/V 同步

- 阅读：`doc/rtc/audio.md`
- 源码：`src/audio/`、`src/av/`
- 课程：`ch04/01_wav_info`、`ch04/02_audio_devices`、`ch04/03_audio_capture`、
  `ch04/04_agc_vad`、`ch04/05_aec_ans`、`ch05/01_av_sync`、
  `ch05/02_audio_render`、`ch05/03_mix_resample`
- 重点：采样格式、帧几何、采集/渲染、重采样、AGC/VAD、项目自选 NLMS AEC、
  项目自选谱减 ANS 和音频主时钟。
- 退出标准：能说明各算法的适用边界，并用生成信号复现统计结果。

## 阶段 4：容器与编解码

- 阅读：`doc/rtc/advanced.md` 第 1 节
- 源码：`src/file/`、`src/codec/`
- 课程：`ch06/01_deflate`、`ch06/02_jpeg_viewer`、`ch06/03_mp4_info`
- 重点：格式解析优先、外部编解码器隔离、合成最小 fixture、工具交叉验证。
- 退出标准：能给出样本偏移、关键帧和误差范围，而不是只看“解码成功”。

## 阶段 5：RTC 信令、NAT 与安全

- 阅读：`doc/rtc/advanced.md` 第 2 节、`doc/rfc/rtc-transport.md`、
  `doc/rfc/media-security.md`
- 源码：`src/rtc/sdp.zig`、`stun.zig`、`ice.zig`、`turn*.zig`、
  `dtls.zig`、`x509.zig`、`srtp.zig`
- 课程：`ch07/02_sdp`、`ch07/03_stun`、`ch07/21_ice_udp`、
  `ch07/22_turn_relay`、`ch07/19_dtls_chain`、`ch07/31_crl_indirect`、
  `ch07/32_turn_incoming`、`ch07/14_srtp_gcm`
- 重点：协议基线版本、属性对齐、完整性覆盖范围、密钥生命周期和降级路径。
- 退出标准：能指出每个协议的 RFC 章节、线格式、已知缺口和测试向量。

## 阶段 6：媒体传输与 DataChannel

- 阅读：`doc/rfc/rtc-transport.md`、`doc/rfc/sctp.md`
- 源码：`src/rtc/rtp.zig`、`rtcp*.zig`、`sctp*.zig`、`common/net.zig`
- 课程：`ch07/04_rtp_rtcp`、`ch07/10_udp_link`、`ch07/23_sctp_runtime`、
  `ch07/28_sctp_auth`、`ch07/30_sctp_reconfig`
- 重点：RTP/RTCP、反馈消息、SCTP chunk、TSN/SSN、重传与部分可靠。
- 退出标准：能解释重排、丢包、AUTH 覆盖范围和流复位后的状态。

## 阶段 7：拥塞控制、流水线、架构与质量

- 阅读：`doc/rtc/advanced.md` 后续章节
- 源码：`src/rtc/congestion.zig`、`pacer.zig`、`jitter_buffer.zig`、
  `recovery.zig`、`pipeline.zig`、`metrics.zig`
- 课程：`ch08/`、`ch09/`、`ch10/`
- 重点：用可重复轨迹比较延迟、丢包、恢复开销和画质指标。
- 退出标准：性能结论必须附素材、参数、工具版本和原始输出位置。

## 继续深入

优先从 `doc/rfc/` 的“项目基线 / 现行标准 / 缺口”矩阵选题，再在
`doc/roadmap.md` 中确认阶段目标。协议升级与运行时补齐应拆成独立任务，避免
一次变更同时改变线格式、API 和课程行为。任何新能力先按
`doc/architecture/rivulet.md` 判断应留在 `teaching-only`、贡献 Rivulet，还是等待
发布包后通过窄适配层成为 `rivulet-backed`。

需要图形化观察时，按 [`doc/architecture/gui.md`](../architecture/gui.md) 查当前
阶段：G0 完成前没有可运行的 GUI，G1 先交付 BufferViewer，G2/G3 再扩展到媒体和
协议状态；这条路线与上述学习阶段并行，不改变协议主线的完成度口径。
