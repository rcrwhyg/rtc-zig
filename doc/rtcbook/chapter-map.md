# C++ 到 Zig 的逐项映射

本文件是移植工作的主索引。每次实现或调整模块时同步更新状态。
协议实现与现行 RFC 状态另见 [`../rfc/README.md`](../rfc/README.md)。

**状态图例**

所有 C++ 路径均相对于外部 GitHub 仓库
<https://github.com/davidapp/rtcbook>。文档里的逻辑路径
`davidapp/rtcbook/Common/Net/DTCPServer.cpp` 映射到该仓库的
`Common/Net/DTCPServer.cpp`；说明见
[`external-reference.md`](external-reference.md)。

| 标记 | 含义 |
|------|------|
| ✅ | 已可编译，有测试或可运行课程 |
| 🚧 | 正在实现 |
| ⬜ | 计划中 |
| ♻️ | 由 Zig 标准库替代，无需移植 |
| 🖥️ | 依赖平台 API，需要通过 C 互操作实现 |

为避免把“有课程”误读为“完整标准或全平台支持”，本表同时使用以下完成度标签：

| 标签 | 含义 |
|------|------|
| 参考移植 | 对照 `davidapp/rtcbook` 的可观察行为实现，并记录差异 |
| 标准库替代 | 使用 Zig 标准库已有能力，不机械复制 C++ |
| 平台替换/后端 | 保留统一接口，改用另一套平台 API；其他平台可能仍是 stub |
| 原创扩展 | 上游没有可运行工程，按已核实目录主题和公开标准独立设计 |
| 计划中 | 尚未实现；状态不能写成完成 |

表中 ✅ 只表示“当前仓库可编译、有测试或可运行课程”，不等于所有平台都有原生后端。

## 1. 公共层（Common/）

### 1.1 基础类型与配置

| C++ | 作用 | Zig 对应 | 状态 | 说明 |
|-----|------|----------|------|------|
| `Common/DTypes.h` | 整数/字符串/句柄别名、位操作宏 | `src/common/types.zig` | ✅ | 直接用 Zig 原生类型；只保留有语义的别名 |
| `Common/DConfig*.h` | 平台宏与头文件 | `@import("builtin").os.tag`、`std.Io` | ♻️ | 不需要配置头；平台差异用 comptime 分支 |
| `Common/Base/DAtomic.h` | `std::atomic_*` 封装 | `std.atomic.Value(T)` | ♻️ | 内存序显式传入 |
| `Common/Base/DXP.h/.cpp` | 字节交换、平台工具 | `std.mem.readInt/writeInt`、`std.mem.byteSwap` | ♻️ | 端序由 API 参数显式指定 |
| `Common/Base/DUtil.h/.cpp` | 杂项工具 | 按需拆分到 `common/`（hex/utf8/file/time） | ♻️ | 不做一个“万能工具”模块，改用标准库与小组件 |

### 1.2 字节与文本

| C++ | 作用 | Zig 对应 | 状态 | 说明 |
|-----|------|----------|------|------|
| `Common/Base/DBuffer.h/.cpp` | 引用计数缓冲区、十六进制/Base64、子缓冲区 | `[]u8` + `std.mem.Allocator`；`src/common/bytes.zig` | ✅/🚧 | 先不做引用计数；所有权显式化。Hex/Base64 用标准库 |
| `DGrowBuffer` | 组包 | `common.bytes.Writer` | ✅ | 显式分配器与端序 |
| `DReadBuffer` | 解包 | `common.bytes.Reader` | ✅ | 越界返回 `error.Truncated` |
| Base16 / Hex | 十六进制转换 | `src/common/hex.zig` + `std.fmt.hexToBytes` | ✅ | 0.17 的 `std.fmt` 只支持编译期长度，且 `fmtSliceHex*` 已移除；运行时切片用 `hex.zig` |
| Base64 | Base64 编解码 | `std.base64` | ♻️ | |
| `Common/Base/DUTF8.h/.cpp` | UTF-8 校验、UTF-16 转换、BOM | `std.unicode` + `src/common/utf8.zig` | ✅ | 校验层改用严格 RFC 3629，保留错误原因与字节偏移；GBK 不实现 |
| `Common/Base/DFile.h/.cpp` | 文件读写 | `std.Io.Dir` / `std.Io.File` + `src/common/file.zig` | ✅ | 所有操作需要 `io`；`readPrefix` 限制读取长度 |
| `Common/Base/DPath.h/.cpp` | 路径拼接/规范化 | `std.Io.Dir.path` | ♻️ | 原 `std.fs.path` 已弃用 |
| `Common/Base/DTime.h/.cpp` | 当前时间 | `src/common/time.zig` | ✅ | 单调/墙钟/NTP 三种读数，纳秒 |
| `Common/Base/DTimer.h/.cpp` | 计时、睡眠 | `src/common/time.zig` 的 `Stopwatch` | ✅ | 实例化计时器；不再需要 CPU 周期标定 |
| `Common/Base/DTest.h` | 测试注册 | `test` 块 + `std.testing` | ♻️ | |

### 1.3 并发与队列

| C++ | 作用 | Zig 对应 | 状态 | 说明 |
|-----|------|----------|------|------|
| `std::mutex` / `DReadWriteLock` | 互斥 | `std.Io.Mutex` / `std.Io.RwLock` | ♻️ | `lock(io)` / `unlock(io)` 需要 `io` |
| `std::condition_variable` | 条件等待 | `std.Io.Condition` | ♻️ | |
| `std::thread` | 线程 | `std.Thread.spawn` | ♻️ | 显式 `join` 或 `detach` |
| `Common/Base/DMsgQueue.h/.cpp` | 命名消息队列 + 处理函数 | `src/common/msg_queue.zig` | ✅ | 实例而非全局注册表；补 `tryPost` 丢帧语义与计数器 |
| `DEvent` / `DSpinLock` | 事件、自旋锁 | `std.Io.Event` / `std.atomic` | ♻️ | |

### 1.4 网络

| C++ | 作用 | Zig 对应 | 状态 | 说明 |
|-----|------|----------|------|------|
| `Common/Net/DNet.h/.cpp` | 网络初始化、错误码、IP 转换 | `std.Io.net` | ♻️ | 无需 WSAStartup；错误是 Zig error |
| `Common/Net/DTCP.h/.cpp` | Socket 基类、同步收发 | `src/common/net.zig` | ✅ | `readExact`/`writeAll`/`readFrameAlloc`；Windows 上不支持连接超时 |
| `Common/Net/DTCPServer.*` | 监听、accept、每连接读取 | `src/protocol/hello_server.zig` | ✅ | accept 线程 + 每连接读线程 + 共享发送线程；有界 FIFO（500，满则丢新帧）与上游 `ServerSend` 队列一致 |
| `Common/Net/DTCPClient.*` | 异步连接、收发线程、回调 | `src/protocol/hello_client.zig` | ✅ | 同步客户端；回调改为返回值/打印 |
| `Common/Net/DUDP*` | UDP | `common/net.zig` 数据报辅助 + `ch07/10_udp_link` | ✅ | `bindUdp`/`sendDatagram`/`receiveDatagram`；Windows 无定时接收 |
| `Common/Net/DIOCPServer.*` | Windows IOCP | `std.Io` 后端 | ♻️ | Zig 的 Io 实现已抽象多路复用；不要手写 IOCP 课程 |
| `Common/Net/DSelectServer.*` | select | `std.Io` 后端 | ♻️ | 同上 |
| `Common/Protocol/DHelloProtocol.h` | HelloRTC 命令字 | `src/protocol/hello.zig` | ✅ | 命令字、分帧、全部 CS/SC 消息编解码 |
| `Common/Protocol/DHelloServer.h` | 服务端协议处理 | `src/protocol/hello_server.zig` | ✅ | 客户端表、广播、单播、GETINFO、CNAME/LEAVE；协议字节已与上游对照 |
| `Common/Protocol/DHelloClient.h` | 客户端协议处理 | `src/protocol/hello_client.zig` | ✅ | 同步发送/接收与消息打印；`GETINFO` 回复用 `decodeGetInfoReply` |

### 1.5 视频

| C++ | 作用 | Zig 对应 | 状态 | 说明 |
|-----|------|----------|------|------|
| `Common/Video/DVideoDefines.h` | 像素格式、旋转、缩放、色彩空间、矩形 | `src/video/format.zig` | ✅ | 行跨度与帧大小计算，含奇数尺寸取整 |
| `Common/Video/DVideoFrame.h/.cpp` | 帧容器、内存类型、时间戳 | `src/video/frame.zig` | ✅ | 单所有者；平面视图；时间戳用 `std.Io.Timestamp` |
| `Common/Video/DVideoI420.h/.cpp` | I420 裁剪/缩放/旋转/转换 | `src/video/i420.zig` | ✅ | copy/crop/rotate/mirror/point scale；上游 `Crop` 是空实现 |
| `Common/Video/DVideoColor.h/.cpp` | RGB/YUV 转换矩阵 | `src/video/color.zig` | ✅ | 850 条上游基准向量逐字节一致；输出是 B,G,R 顺序；BT.709 full 为扩展；缺陷见 [`reference-defects.md`](reference-defects.md) |
| `Common/Video/DVideoFormat.h/.cpp` | 格式转换（YUY2/RAW/I420/ARGB） | `src/video/convert.zig` | ✅ | 上游 `RAWToI420` 是空实现；翻转交给 `file/bmp.zig` |
| `Common/Video/DRenderQueue.h/.cc` | 渲染帧队列/同步 | `src/video/render_queue.zig` | ✅ | 有界队列 + 丢帧策略 + `Pacer`；上游无上限与节奏 |
| `Common/Video/DVideoCapture.*` | 采集抽象 | `src/video/capture.zig` | ✅ | 设备枚举、打开、I420 回调；上游这个类本身是空的 |
| `Common/COMBridge/*` | Windows DirectShow 采集 | `src/video/platform/windows_mf.zig` | ✅ | 改用 Media Foundation Source Reader；`@cImport` 在 0.17 已移除，用 `addTranslateC` |
| `Common/OCBridge/*` | macOS/iOS AVFoundation | `src/video/platform/stub.zig` | ⬜ | 统一接口已就位；macOS/iOS 后端后续，当前非 Windows 返回 `UnsupportedPlatform` |
| `Ref/libyuv/*` | YUV 参考实现 | 自行实现 + 测试向量 | ✅ | 不移植 libyuv 汇编；颜色矩阵/转换有独立测试 |

### 1.6 音频

| C++ | 作用 | Zig 对应 | 状态 | 说明 |
|-----|------|----------|------|------|
| 第 4 章采集 | WASAPI / CoreAudio / AAudio | `src/audio/capture.zig` + `platform/wasapi.zig` | ✅ Windows / ⬜ macOS・Linux・移动端 | Windows 共享模式 f32；回调取帧；CoreAudio/AAudio/ALSA 尚未实现 |
| 第 5 章渲染 | 平台输出 | `src/audio/render.zig` + `platform/wasapi.zig` | ✅ Windows / ⬜ 其他平台 | Windows 回调填 f32；统计 glitch；其他平台当前返回 `UnsupportedPlatform` |
| 设备枚举 | WASAPI 端点 | `src/audio/device.zig` | ✅ Windows / ⬜ 其他平台 | 采集/渲染分开，标出默认设备；非 Windows 仍是 stub |
| WAV | RIFF/WAVE 读写 | `src/audio/wav.zig` | ✅ | 上游无对应代码；解析/写入均自行实现，严格校验格式字段 |
| 音频格式与帧 | PCM 格式、帧几何 | `src/audio/format.zig`、`frame.zig` | ✅ | 交错布局；u8/s16/s24/s32/f32 |
| 测试信号 | 正弦波生成 | `src/audio/tone.zig` | ✅ | S16/F32；用于无样本文件的课程 |
| AEC/AGC/ANS/VAD | 预处理 | `src/audio/aec.zig`、`ans.zig`、`preprocess.zig` + `fft.zig` | ✅ | AGC/VAD/AEC/ANS；AEC/ANS 为独立实现 |
| 重采样 | 线性/多相 | `src/audio/resample.zig` | ✅ | 线性插值；48k→16k 长度/过零测试 |
| 混音与限幅 | 增益/相加/钳位 | `src/audio/mixer.zig` | ✅ | 削波前统计峰值与超限样本数 |

**说明**：上游没有音频公共层，也没有 Windows 音频工程；第 4-5 章的 Zig 模块均为
项目原创。课程章节归属只对应目录主题，具体算法不声称来自书籍正文。

### 1.7 文件格式

| C++ | 作用 | Zig 对应 | 状态 | 说明 |
|-----|------|----------|------|------|
| `Common/File/DBmpFile.*` | BMP 读写 | `src/file/bmp.zig` | ✅ | 24/32 位、`BI_RGB`、自顶/自底向上；与样本文件交叉验证 |
| `Common/File/DJpegFile.*` | JPEG（C++ 中为占位） | `src/file/jpeg.zig` | ✅ | baseline 8-bit、4:4:4/4:2:2/4:2:0、RSTn、RGB24；ffmpeg 对照；`ch06/02_jpeg_viewer` |
| `Common/File/DAVIFile.*` | AVI（C++ 中为占位） | `src/file/avi.zig` | ✅ | 上游只是 OpenCV 包装，本移植自行实现 RIFF 解析；见第 3 章说明 |
| `Common/File/DMP4File.*` | MP4（占位） | `src/file/mp4.zig` | ✅ | box 树 + 样本表；`ch06/03_mp4_info` |
| `Common/File/DFLVFile.*` | FLV（占位） | `src/file/flv.zig` | ⬜ | 计划中，尚无实现 |
| `Common/File/DZipFile.*` | ZIP（占位） | `std.compress.flate` + 待实现 ZIP 目录解析 | ⬜ | 仅 Deflate 已封装，ZIP 容器解析仍计划中 |
| `Third/FFmpeg/*` | FFmpeg 封装 | 暂不引入 | ⬜ | 只有第 6 章以后需要，且会引入 C 依赖 |
| `Third/OpenH264/*` | H.264 编解码 | `src/codec/h264.zig` + `openh264_shim.c` | ✅ Windows | 固定 SHA-256、规范化绝对路径后加载 x64 DLL；上游只带 32 位二进制，见 `third_party/openh264` |

### 1.8 测试、脚本与第三方

| C++ | 作用 | Zig 对应 | 状态 | 说明 |
|-----|------|----------|------|------|
| `Test/Base/DTestBuffer.*` | DBuffer 测试 | `src/common/bytes.zig` 的 `test` 块 | ✅ | 字节布局/截断/端序 |
| `Test/Base/DTestMsgQueue.*` | 消息队列测试 | `src/common/msg_queue.zig` 测试 | ✅ | 并发/关闭/背压/容量边界 |
| `Test/Base/DTestUTF8.*` | UTF-8 测试 | `src/common/utf8.zig` 测试 | ✅ | 严格 RFC 3629：截断/过长/代理区/超范围 |
| `Test/Net/DTestTCPClient.*` | TCP 客户端测试 | `src/common/net.zig` 回环测试 | ✅ | 连接/收发/帧；超时受 Windows 限制 |
| `Test/TestCommon/main.cpp` | 测试入口 | `zig build test` | ♻️ | |
| `Script/color.py` | 颜色/图像辅助脚本 | 需要时放 `tools/` | ⬜ | 不进入库代码 |
| `WTL/` | Windows 模板库 | 不移植；可选 native GUI 另行设计 | — | 不复刻 WTL/Tk；见 `doc/architecture/gui.md`，G0 前无 GUI |
| `Third/FFmpeg`、`Third/OpenH264` | 外部编解码库 | OpenH264 ✅（`codec/`），FFmpeg ⬜ | ✅/⬜ | OpenH264 运行时加载；FFmpeg 仍评估中 |

## 2. 第 1 章课程

| 上游示例 | 主题 | Zig 课程 | 依赖 | 状态 |
|----------|------|----------|------|------|
| `ch01/00_HelloWorld` | 工具链与最小程序 | `src/chapters/ch01/hello_world.zig` | — | ✅ |
| `ch01/01_BufferViewer` | 字节、十六进制、缓冲区查看 | `src/chapters/ch01/buffer_viewer.zig` | `common/hex` + `std.base64` | ✅ |
| `ch01/02_TextViewer` | ASCII/GBK/Unicode/UTF-8 | `src/chapters/ch01/text_viewer.zig` | `common/utf8` + `std.unicode` | ✅ |
| `ch01/03_HelloRTC` | TCP 服务端、组包/解包 | `ch01/hello_rtc_server.zig` | `protocol/hello` + `common/net` | ✅ |
| `ch01/04_HelloRTC_Win` | 客户端与 UI | `ch01/hello_rtc_client.zig` | 同上 | ✅ |

**移植要点**

- C++ 的 `DBuffer` 是引用计数；Zig 版先使用“单一所有者 + 借用切片”。跨线程传递时再引入引用计数或消息队列所有权转移。
- `DReadBuffer` 不检查越界；Zig 版必须返回错误。
- BufferViewer/TextViewer 的 Windows 对话框不移植，改为 CLI/ANSI 输出，保持“观察字节”的教学目标。
- 桌面 GUI 若进入 `G1-GUI-BUFFER`，也不复刻 Win32 对话框，而是从同一类型化模型提供 hex/ASCII 与转换视图；见 `doc/architecture/gui.md`。
- `ToHexList` 在 C++ 中每行末尾多一个空格，并在结尾多一个空行；Zig 版默认保留行尾空格、不复制空行，`DumpOptions.legacy_trailing_newline = true` 可复原上游的空行。
- BufferViewer 新增 `xxd` 布局输出，已与 `xxd` 逐字节对照。
- TextViewer 的校验比上游 `DUTF8::isUTF8` 更严格：拒绝 5/6 字节形式、过长编码、代理区、超出 U+10FFFF；并把输入当作字节切片而不是 NUL 结尾字符串。这是有意偏差。
- TextViewer 只实现 UTF-8 ⇄ UTF-16LE；GBK 需要码表或平台 API，暂不实现，`--encodings` 会显式说明。

## 3. 第 2 章课程

| 上游示例 | 主题 | Zig 课程/模块 | 状态 |
|----------|------|----------------|------|
| `ch02/01_BitmapViewer` | BMP 解析与显示 | `src/chapters/ch02/bitmap_viewer.zig` + `file/bmp.zig` | ✅ |
| `ch02/02_CaptureDevice*` | 采集设备枚举 | `src/chapters/ch02/capture_devices.zig` + `video/capture.zig` | ✅ |
| `ch02/03_AVCapture*` / `03_Camara1Capture` / `03_DSCapture` | 各平台采集 | 统一接口 + Windows Media Foundation 后端 | ✅ Windows / ⬜ Apple・Android |
| `ch02/04_AVCapture*` / `04_Camara1Capture` / `04_DSCapture` | 定时器与帧管理 | `src/chapters/ch02/capture_queue.zig` + `video/render_queue.zig` | ✅ Windows / ⬜ Apple・Android |
| `ch02/04_Time` | 时间戳与计时 | `common/time.zig` | ✅ |
| `ch02/04_SteadyClock` | 单调时钟 | `std.Io.Clock.awake` | ♻️ |
| `ch02/04_SystemClock` | 墙钟 | `std.Io.Clock.real` | ♻️ |
| `ch02/04_TimeCast` | 时间类型转换 | `std.Io.Timestamp/Duration` | ♻️ |

**平台策略**：Windows 优先（当前主机），用 Media Foundation Source Reader；接口不暴露平台类型。Linux 用 V4L2。Apple/Android 后置。

**采集偏差说明**：

- 上游用 DirectShow graph + 自定义 sink filter；本移植用 MF Source Reader，并在后端统一转成 I420。行为差异只在驱动兼容性，不在接口。
- 上游第 2 章的 03/04 示例把帧画到窗口；当前 Zig 版不引入 GUI，改为统计帧率并保存一帧 PPM/原始 I420。可选 GUI 的媒体显示排在 `G2-GUI-MEDIA`，不改变现有 headless 课程。
- 枚举只打印设备名与 symbolic link，不提供 DirectShow 的设置对话框；`--open` 用于查看实际协商到的尺寸/帧率/驱动格式。
- 本机实测：请求 640×480@30，驱动协商到 640×360@30；暗光下实际约 9 fps，驱动时间戳一致。
- `ch02/04_capture_queue` 把采集接入有界队列：`oldest` 策略延迟 29.7/32.9/47.4 ms，`newest` 为 52.4/121.5/129.2 ms（合成 60→30 fps、容量 2、每帧 50 ms）。

## 4. 第 3 章课程

| 上游示例 | 主题 | Zig 课程/模块 | 状态 |
|----------|------|----------------|------|
| `ch03/01_RenderQueue` | 渲染队列 | `src/chapters/ch03/render_queue.zig` | ✅ |
| `ch03/02_Render_win` / `_mac` | 平台渲染 | 待建立统一 `video/renderer.zig` + 平台后端 | ⬜ |
| `ch03/03_GLUT` | OpenGL/GLUT | 软件渲染器或后续接 GLFW/SDL | ⬜ |
| `ch03/04_AVIPlayer` | AVI 解析与播放 | `file/avi.zig` + `ch03/avi_player.zig` | ✅ |

**新增课程**：`ch03/05_avi_decode` 是 Zig 侧扩展，不在上游目录中；它用 OpenH264 把 AVI 的访问单元解成 I420，250 帧实测 305 帧/秒。`ch03/06_avi_playback` 进一步把解码帧接入有界队列，按帧率消费。

**AVI 偏差说明**：上游 `ch03/04_AVIPlayer` 用 OpenCV 的 `VideoCapture` 读帧，没有自己的容器解析代码，所以没有可逐行对照的实现。Zig 版直接解析 RIFF/AVI（`avih`/`strl`/`movi`/`idx1`），并用 `tools/riff_dump.py` 与样本交叉验证；样本 829,208 字节、640×360、901 帧、4 个关键帧、帧数据全部来自 `idx1`。播放部分暂不接解码器，只验证容器、帧边界与 Annex-B NAL 切分。

**取舍**：默认构建仍不引入 GUI 依赖。渲染课程先输出 PPM/BMP 或 ANSI 半块字符画，保证在 CI 和终端可验证。可选 native GUI 教学工作台另按 `doc/architecture/gui.md` 的 `G0-G3` 推进；G0 通过前不把 OpenGL/SDL 或其他 UI 框架加入默认构建。

## 5. 第 4-5 章课程

| 主题 | Zig 模块 | 状态 |
|------|----------|------|
| 音频格式与帧 | `audio/format.zig` | ✅ |
| WAV 读写 | `audio/wav.zig` | ✅ |
| 正弦波测试信号 | `audio/tone.zig` | ✅ |
| 重采样 | `audio/resample.zig` | ✅ |
| 混音/增益/限幅 | `audio/mixer.zig` | ✅ |
| 设备枚举 | `audio/device.zig` + WASAPI（CoreAudio/AAudio/ALSA 计划中） | ✅ Windows only |
| 采集 | `audio/capture.zig` + WASAPI | ✅ Windows only |
| 渲染 | `audio/render.zig` + WASAPI | ✅ Windows only |
| AEC/AGC/ANS/VAD | `audio/aec.zig`、`ans.zig`、`preprocess.zig` + `fft.zig` | ✅ AGC/VAD/AEC/ANS |
| 音视频同步 | `av/sync.zig` | ✅ 音频主时钟、等待/丢帧调度 |

**WASAPI 实测**：本机 `SetEventHandle` 返回 `E_ACCESSDENIED`，后端改用 1 ms 轮询。采集 2 秒得到 198 个包（480 帧/包）、QPC 跨度 1.970 s、峰值 1.080；渲染 2 秒写入 97,056 帧（2.022 s）、0 glitch。细节见 `doc/rtc/audio.md` 3.4。

**课程**：`ch04/02_audio_devices`、`ch04/03_audio_capture`、`ch04/04_agc_vad`、
`ch04/05_aec_ans`、`ch05/01_av_sync`、`ch05/02_audio_render`、
`ch05/03_mix_resample`。

**上游缺陷**：BT.709 limited 的蓝色系数、G/R 取整等已逐项登记在 [`reference-defects.md`](reference-defects.md)；legacy 路径保留兼容基准，精确修复由 `bt709_exact` 提供。

**音画同步实测**：`example.avi` 901 帧 × 4 遍、48 kHz f32 渲染设备，120.1 秒内 3604 帧全部呈现，0 丢帧；A/V 偏差 min -5.0 / avg 7.9 / max 35.0 ms。音频设备时钟相对单调时钟漂移 -11.5 ms（min -14.8 / max 6.8），但视频紧跟音频主时钟，偏差不发散。

**AGC/VAD 实测**：极静段增益升到 7.96，响段降到 0.28，输出 RMS 稳定在 0.10 附近，0 削波；VAD 200 块中 102 块 active（含 2 块 hangover），3 次切换。

**AEC/ANS 实测**：`ch04/05_aec_ans` 合成 5 秒、48 kHz 单声道，回声为 80 样本
延迟/0.6 增益 + 37 样本反射/−0.25 增益。256 taps NLMS 稳态 ERLE **18.6 dB**；
双讲冻结 49,628 样本（1.03 s，约等于近端时长）；谱减法在噪声尾部把 RMS 从
0.01160 降到 0.00143（**18.2 dB**）。上游没有 AEC/ANS 参考代码；NLMS 和谱减法是
项目原创选择，不声称书中使用了这两个算法。

**混音/重采样实测**：440+660 Hz、48 kHz、1 秒，混音后峰值 0.953、RMS 0.500；48k→16k 重采样后过零次数仍为 1319；1.5 倍增益时 45,760 个样本削波，重采样文件峰值被钳到 1.000。

**课程**：`ch04/01_wav_info`（生成/解析）、`ch05/03_mix_resample`（混音/重采样）。

## 6. 第 6-10 章（无上游示例）

**本节全部是原创教学扩展，不是上游 C++ 工程的逐行移植。** 状态列表示 Zig 侧课程
和模块的实现程度，不代表完整标准或生产级实现。

| 章节 | 计划模块 | 验证方式 | 状态 |
|------|----------|----------|------|
| 6 文本压缩 | `codec/deflate.zig`（封装 `std.compress.flate`） | ✅ raw/zlib/gzip；Python 双向解压 |
| 6 图像压缩 | `file/jpeg.zig` | ✅ baseline 4:4:4/4:2:0；ffmpeg 对照最大差 3 |
| 6 视频容器 | `file/mp4.zig` | ✅ box/样本表；10 帧 avc1 样本验证 |
| 6 视频编解码 | `codec/h264.zig`（运行时加载 OpenH264） | ✅ H.264 解码；其他编解码器未做 |
| 6 音频编解码 | `codec/opus.zig`（格式/封装优先） | 解析 Ogg/Opus 包 | ⬜ |
| 7 信令/SDP | `rtc/sdp.zig` | ✅ 解析/序列化、Offer/Answer 交集与答案生成 |
| 7 STUN/TURN/ICE | `rtc/stun.zig`、`rtc/ice.zig`、`rtc/turn.zig`、`rtc/turn_server.zig` | ✅ STUN Binding + MI/FP；ICE 候选/配对/检查 + 角色冲突/consent + restart/TCP 候选（RFC 6544）；TURN 消息 + 真实 UDP 中继 + 认证/配额/EVEN-PORT + TCP allocation（RFC 6062）；`ch07/22_turn_relay`、`ch07/26_turn_auth`、`ch07/27_turn_tcp` |
| 7 DTLS | `rtc/dtls.zig`、`rtc/x509.zig` | ✅ 记录层/握手帧/cookie、X25519、PRF、AES-GCM、Finished、分片重组、重传定时器、ECDSA ServerKeyExchange、X.509 证书/keyUsage/pathLen/IPv4・IPv6 SAN/nameConstraints/CRL/basic OCSP、CertificateVerify |
| 7 SRTP | `rtc/srtp.zig` | ✅ AES-CM/HMAC-SHA1-80；AES-128-GCM；RFC 5764 导出；RFC 3711 KDF 向量；SRTCP/重放窗口/ROC |
| 7 RTP/RTCP | `rtc/rtp.zig`、`rtc/rtcp.zig`、`rtc/rtcp_fb.zig` | ✅ RTP 头/扩展；RTCP SR/SDES/BYE；NACK/PLI/FIR/REMB/TWCC |
| 7 SCTP | `rtc/sctp.zig`、`rtc/sctp_runtime.zig` | ✅ CRC-32c、DATA/SACK/INIT、重传、DCEP、FORWARD-TSN、RE-CONFIG、发送端 cwnd/RTO、AUTH、多路径/PMTU、add-streams/SSN 重置 |
| 8 拥塞控制 | `rtc/congestion.zig` | ✅ 延迟斜率 + 丢包 AIMD；`ch08/01_congestion` |
| 8 抖动缓存/Pacer | `rtc/jitter_buffer.zig`、`rtc/pacer.zig` | ✅ 自适应延迟、漏桶；`ch08/02_jitter_buffer` |
| 8 FEC/重传 | `rtc/recovery.zig` | ✅ NACK 缓存、4+1 XOR FEC；`ch08/03_recovery` |
| 9 架构 | `rtc/pipeline.zig` | ✅ 有界通道/背压/丢弃策略；`ch09/01_pipeline`；真实多节点回环 `ch09/03_loopback` |
| 10 指标 | `rtc/metrics.zig` | ✅ 直方图/会话指标/PSNR/SSIM；`ch10/01_metrics`、`ch10/02_quality`；VMAF/PESQ 走外部工具（`ch10/03_quality_tools`） |

**课程**：`ch06/01_deflate`（raw/zlib/gzip 往返）、`ch06/02_jpeg_viewer`（baseline → RGB/PPM）、`ch06/03_mp4_info`（box/样本表）。

**第 7 章课程**：`ch07/02_sdp`（Offer/Answer）、`ch07/03_stun`（Binding/XOR-MAPPED-ADDRESS）、`ch07/04_rtp_rtcp`（RTP + SR/SDES）、`ch07/05_rtcp_feedback`（NACK/PLI/FIR/REMB/TWCC）、`ch07/06_dtls`（cookie 交换、密钥调度、Finished）、`ch07/07_ice`（候选/配对/检查）、`ch07/08_turn`（分配/ChannelData）、`ch07/09_sctp`（关联/DataChannel）、`ch07/10_udp_link`（真实 UDP：STUN + RTP + RR）、`ch07/11_dtls_link`（真实 UDP：分片 ClientHello + 重传 + cookie）、`ch07/12_srtp`（DTLS 导出 → SRTP 加密媒体）、`ch07/13_srtcp`（SRTCP + 重放窗口 + ROC）、`ch07/14_srtp_gcm`（AES-128-GCM）、`ch07/15_dtls_auth`（ECDSA ServerKeyExchange）、`ch07/16_dtls_cert`（X.509 证书链）、`ch07/17_dtls_verify`（CertificateVerify）、`ch07/18_srtp_mki`（MKI 与主密钥轮换）、`ch07/19_dtls_chain`（X.509 链验证/OCSP）、`ch07/20_srtp_kdr`（非零 KDR）、`ch07/21_ice_udp`（真实 UDP：角色冲突与 consent）、`ch07/22_turn_relay`（真实 TURN 中继）、`ch07/23_sctp_runtime`（拥塞/RTO/流复位/FORWARD-TSN）、`ch07/24_ice_restart`（新 ufrag/password、清单/consent 重置、角色保留）、`ch07/25_ice_tcp`（RFC 6544 配对 + RFC 4571 分帧）、`ch07/26_turn_auth`（401/438/441/486/442、配额、EVEN-PORT）、`ch07/27_turn_tcp`（RFC 6062 Connect/ConnectionBind）、`ch07/28_sctp_auth`（AUTH 与密钥轮换）、`ch07/29_sctp_paths`（心跳/多路径/PMTU）、`ch07/30_sctp_reconfig`（add-streams/SSN 重置）、`ch07/31_crl_indirect`（间接/delta CRL）、`ch07/32_turn_incoming`（入站 TCP peer）。`ch07/01` 预留给信令概念/控制通道。

**第 8 章课程**：`ch08/01_congestion`（2→1 Mbit/s 链路、延迟+丢包）、`ch08/02_jitter_buffer`（固定 vs 自适应）、`ch08/03_recovery`（NACK vs FEC）。

**第 9-10 章课程**：`ch09/01_pipeline`（背压/丢弃策略）、`ch09/02_topology`（Mesh/SFU/MCU）、`ch09/03_loopback`（3 客户端 + 中继的真实 UDP 回环）、`ch10/01_metrics`（会话指标）、`ch10/02_quality`（PSNR/SSIM）、`ch10/03_quality_tools`（输出 Y4M/WAV 供 VMAF/PESQ 验收）。

## 7. 明确不做的事情

- 不移植 WTL 界面、COM 桥接的完整实现；只保留协议/媒体行为。
- 不移植 libyuv 的汇编优化；先写清晰实现，再用测试向量校验。
- 不为了“看起来像 C++”而保留引用计数、虚基类、宏。
- FFmpeg 仍不在第一版；OpenH264 通过运行时加载 DLL 引入，不增加链接依赖。
