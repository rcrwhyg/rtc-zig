# 在新电脑上继续开发

## 1. 必需环境

| 依赖 | 版本 | 检查 |
|------|------|------|
| Zig | **0.17.1** | `zig version` |
| Git | 任意较新版本 | `git --version` |

仓库根目录有 `.zigversion`（内容 `0.17.1`）。官方稳定版可在
<https://ziglang.org/download/> 核对；如果你使用版本管理器，确保它识别该文件。

## 2. 克隆仓库

```sh
git clone https://github.com/rcrwhyg/rtc-zig.git
cd rtc-zig
```

公开主线位于 GitHub。Codeup 只保留为历史远端，不再作为新贡献的默认基线。

## 3. 首次验证

```sh
zig version            # 必须是 0.17.1
zig build verify       # 测试、格式、课程清单和两个 CLI 冒烟课程
```

`zig build verify` 当前会运行 406 个单元测试、`fmt-check`、`list`、
`ch01/00_hello_world`、`ch07/30_sctp_reconfig`、`ch02/01_bitmap_viewer` 和
`ch03/04_avi_player`。在 Windows 目标上还会运行一帧 OpenH264 解码冒烟。

需要阅读或使用随书 C++ 源码时，按
[`rtcbook/external-reference.md`](rtcbook/external-reference.md) 把参考仓库单独
克隆到 `../rtcbook`；不要把源码复制进本仓库。

预期课程：

```text
ch01/00_hello_world
ch01/01_buffer_viewer
ch01/02_text_viewer
ch01/03_hello_rtc_server
ch01/04_hello_rtc_client
ch02/01_bitmap_viewer
ch02/02_capture_devices
ch02/03_capture_frames
ch02/04_capture_queue
ch03/01_render_queue
ch03/04_avi_player
ch03/05_avi_decode
ch03/06_avi_playback
ch04/01_wav_info
ch04/02_audio_devices
ch04/03_audio_capture
ch04/04_agc_vad
ch04/05_aec_ans
ch05/01_av_sync
ch05/02_audio_render
ch05/03_mix_resample
ch06/01_deflate
ch06/02_jpeg_viewer
ch06/03_mp4_info
ch07/02_sdp
ch07/03_stun
ch07/04_rtp_rtcp
ch07/05_rtcp_feedback
ch07/06_dtls
ch07/07_ice
ch07/08_turn
ch07/09_sctp
ch07/10_udp_link
ch07/11_dtls_link
ch07/12_srtp
ch07/13_srtcp
ch07/14_srtp_gcm
ch07/15_dtls_auth
ch07/16_dtls_cert
ch07/17_dtls_verify
ch07/18_srtp_mki
ch07/19_dtls_chain
ch07/20_srtp_kdr
ch07/21_ice_udp
ch07/22_turn_relay
ch07/23_sctp_runtime
ch07/24_ice_restart
ch07/25_ice_tcp
ch07/26_turn_auth
ch07/27_turn_tcp
ch07/28_sctp_auth
ch07/29_sctp_paths
ch07/30_sctp_reconfig
ch07/31_crl_indirect
ch07/32_turn_incoming
ch08/01_congestion
ch08/02_jitter_buffer
ch08/03_recovery
ch09/01_pipeline
ch09/02_topology
ch09/03_loopback
ch10/01_metrics
ch10/02_quality
ch10/03_quality_tools
```

## 4. 独立校验脚本

测试里的外部向量都可以用 `tools/` 下的标准库脚本重新生成，便于换环境后复核：

| 脚本 | 生成内容 |
|------|----------|
| `tools/dtls_vectors.py` | DTLS PRF、master secret、key block、Finished |
| `tools/srtcp_vectors.js` | SRTCP 会话密钥（label 0x03/0x04/0x05）、受保护报文、GCM 128/256 KDF |
| `tools/color_exact_vectors.py` | 20 位定点 BT.601/BT.709 exact 颜色矩阵向量 |
| `tools/ice_turn_vectors.py` | ICE 配对优先级、STUN MESSAGE-INTEGRITY/FINGERPRINT、TURN 长期密钥 |
| `tools/sctp_vectors.py` | CRC-32c 检查值与示例包 |
| `tools/sctp_auth_vectors.py` | RFC 4895 AUTH 的 SHA-1/SHA-256 MAC，用 Python `hmac` 独立复算 |
| `tools/quality_vectors.py` | PSNR/SSIM 向量 |
| `tools/riff_dump.py` | 独立 RIFF/AVI 递归打印器 |
| `tools/interop/` | C++ 编解码基准与活体 TCP 互通 |

## 5. 外部参考源码

随书 C++ 仓库位于
<https://github.com/davidapp/rtcbook>。本仓库不保存、不打包、不上传参考源码树。

需要本地源码或样本时：

```sh
git clone https://github.com/davidapp/rtcbook.git ../rtcbook
```

约定：

- 文档和源码注释中的 `davidapp/rtcbook/<path>` 是逻辑路径，映射为
  `https://github.com/davidapp/rtcbook/blob/main/<path>`。
- `../rtcbook` 位于本项目之外，可以随时 `git pull` 跟随上游，但不要复制进本项目。
- 测试不得读取 `../rtcbook`；必须使用代码内合成数据或 `testdata/`。
- `testdata/rtcbook/` 例外地保留两份 MIT 合规的 BMP/AVI 课程样本，用于离线运行
  默认课程；来源、提交、blob、SHA-256 与更新规则见
  [`../testdata/rtcbook/README.md`](../testdata/rtcbook/README.md)。
- 路径映射、许可证和互通用法见
  [`rtcbook/external-reference.md`](rtcbook/external-reference.md)。

## 6. 在编辑器/Agent 中打开

请把 **`rtc-zig` 目录作为工作区根目录**打开，而不是 `rtcbook-main`。这样 Zed 才能发现：

- `rtc-zig/AGENTS.md`（项目规则）
- `rtc-zig/.agents/skills/rtc-chapter`（仓库专属课程技能）

如果打开的是 `rtcbook-main`，它们不会自动生效。

## 7. Windows 注意事项

最初在 Zig 0.17.0 Windows 上观察到以下网络后端限制（详见
`doc/zig/0.17-notes.md` 第 15 节）：

- 不支持连接超时；`net.connect` 在 Windows 忽略 timeout。
- `operateTimeout` 返回 `ConcurrencyUnavailable`。
- 跨线程 `shutdown` 一个正在阻塞读的 socket 会 `unreachable`。

因此 HelloRTC 客户端是同步的，服务端 `stop` 等待客户端自行断开。这些限制最初在
Windows + Zig 0.17.0 上实测；在 Windows + 0.17.1 上重新验证前继续作为保守约束。

## 7.1 macOS 注意事项（换机器）

macOS 只需要 Git 与 **Zig 0.17.1**；全部课程、文档、向量和脚本都在仓库里，没有需要重新生成的本地资产。

```sh
git clone https://github.com/rcrwhyg/rtc-zig.git
cd rtc-zig
zig version                    # 0.17.1；brew 若不是这个版本，用 ziglang.org tarball 或 zigup 0.17.1
zig build verify               # 406/406 + fmt-check + CLI 冒烟
zig build run -- list | grep -c '^  ch'   # 64
```

2026-12-25 已在 macOS 实测：406/406 测试通过，`zig build verify` 通过，
`zig build -Dtarget=x86_64-windows` 通过；下列平台降级课程均以退出码 0 结束：

- 采集与音频设备后端只有 Windows（Media Foundation / WASAPI）：`ch02/02`、`ch02/03`、`ch04/03`、`ch04/04`、`ch04/05` 打印 `UnsupportedPlatform`；`ch02/04 --synthetic` 完整运行并输出队列统计。
- OpenH264 只有 Windows DLL：`ch03/05`、`ch03/06`、`ch05/01` 打印 `UnsupportedPlatform` 后退出；`ch03/04_avi_player` 的容器解析不受影响。
- GitHub Actions 在 Ubuntu、macOS、Windows 原生运行 `zig build verify`，并在
  Android arm64 与 iOS arm64 目标上编译纯 Zig 核心。移动端目前是编译门禁，不表示
  已实现移动采集/渲染后端。
- `tools/interop/` 只保留 C++ harness 源码；公开仓库不提供依赖外部源码的
  `zig build interop*` 目标，避免缺少参考仓库时破坏构建。
- 可选外部工具：`brew install ffmpeg openssl`、`python3 -m pip install pesq numpy`、`node`；只用于质量与证书链交叉验证。

继续工作的入口仍是 [`status.md`](status.md) 顶部的“换机器继续（macOS）”。

## 8. 从哪个任务继续

1. 先看 **`doc/status.md`**：它记录了最后一次停在哪、下一步做什么。
2. 再看 `doc/roadmap.md` 的“当前状态”“平台与验证矩阵”和“后续工作目标与里程碑”了解全貌。
3. 看 `doc/rtcbook/chapter-map.md` 的状态列，找 ⬜ 项。
4. 上游缺陷、近似与有意偏差见 `doc/rtcbook/reference-defects.md`；移植阶段不要静默修复。
5. 新增课程先读 `.agents/skills/rtc-chapter/SKILL.md`；Zig、移植和协议通用工作流可由全局
   `zig-0-17`、`rtc-media-zig-porting`、`rtc-protocol-engineering` 加速，但未安装这些全局
   技能时仍以 `AGENTS.md` 和 `doc/` 为准。
6. 修改后运行：

```sh
zig build verify
```

## 9. 本仓库不包含的内容

| 内容 | 原因 | 获取方式 |
|------|------|----------|
| 书籍正文、图表 | 版权 | 购买正版书籍 |
| macOS/Linux 真实摄像头/麦克风采集后端 | 当前只有 Windows 后端，其余平台返回 `UnsupportedPlatform` | 按 `doc/roadmap.md` 的 `M2`、`P1-MAC`、`P2-LINUX` 开发 |
| FFmpeg 源码 | 体积、许可证 | 另行获取 |
| 随书 C++ 源码与样本 | 保持外部链接，不随本项目再分发 | <https://github.com/davidapp/rtcbook> |

OpenH264 的四个编译头文件和 x64 DLL 位于 `third_party/openh264/`，附带其
BSD-2-Clause 许可证。需要派生测试数据时，把它保存为 `testdata/` 下足够小的自有
fixture，或在测试内合成，不依赖外部参考仓库。
