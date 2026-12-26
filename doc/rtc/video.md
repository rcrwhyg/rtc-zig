# 第 2-3 章：视频帧、采集与渲染

覆盖书籍目录第 2、3 章主题。上游可核对的参考源码包括 `ch02/`、`ch03/`、
`Common/Video/`、`Common/File/DBmpFile.*`、`Common/COMBridge/` 和
`Common/OCBridge/`；CLI、Media Foundation 后端和其他原创扩展单独标注。

## 1. 像素与颜色

### 1.1 视觉与采样

- 人眼对亮度（luma）比对色度（chroma）更敏感，这是 YUV 子采样的基础。
- 颜色空间描述“分量如何解释”；传输格式描述“分量如何排列与量化”。
- 常见范围：
  - **Full range**：Y 0-255，U/V 0-255（以 128 为中心）。
  - **Limited/TV range**：Y 16-235，U/V 16-240（8 bit）。
- 常见标准：BT.601（SD）、BT.709（HD）、BT.2020（UHD/HDR）。

### 1.2 上游的像素格式枚举

`Common/Video/DVideoDefines.h` 的 `DPixelFmt` 与实际字节序存在命名不一致，移植时必须按代码而不是名字：

| 枚举 | 实际字节/排列 | 说明 |
|------|----------------|------|
| `RGB24` | `[B,G,R][B,G,R]...` | `DVideoColor::RAWToYRow` 用 `[0]=B,[1]=G,[2]=R`，即 **BGR24** |
| `RAW` | 同上，但行按 BMP 规则 4 字节对齐、自底向上 | 需要 stride/行序处理 |
| `ARGB` | 注释为 `[B,G,R,A]` | 与名称不一致，务必看转换代码 |
| `ABGR` | 注释为 `[R,G,B,A]` | |
| `BGRA` | 注释为 `[A,R,G,B]` | |
| `RGBA` | 注释为 `[A,B,G,R]` | |
| `RGB565` | 16 bit | 行宽 `width*2` |
| `I420` / `IYUV` | `Y` 平面 + `U` 平面 + `V` 平面 | 4:2:0 |
| `YV12` | `Y` + `V` + `U` | 4:2:0，U/V 顺序相反 |
| `NV12` | `Y` + `UVUV...` | 4:2:0，U/V 交错 |
| `NV21` | `Y` + `VUVU...` | 4:2:0，V/U 交错 |
| `YUY2` | `Y0,U0,Y1,V0` | 4:2:2，行宽 `width*2` |
| `MJPG` | JPEG 压缩帧 | 需要解码 |

> 结论：不要根据枚举名直接写转换；以 `DVideoColor.cpp` 和平台回调的实际格式为准。Zig 版应在类型名或注释中明确字节序，例如 `Bgr24`、`Bgra`。

### 1.3 I420 布局

I420（又称 IYUV）是 4:2:0 平面格式：

```text
Y plane:  width × height
U plane:  ceil(width/2) × ceil(height/2)
V plane:  ceil(width/2) × ceil(height/2)
```

内存顺序：`YYYY... UUUU... VVVV...`。

上游 `DVideoFrame`：

- Y 行宽 = `width`；
- U/V 行宽 = `ceil(width/2)`；
- 总大小 = `width*height + 2 * ceil(width/2) * ceil(height/2)`；
- 平面连续存放，没有额外 padding。

奇宽/奇高时使用向上取整，这一点在 `GetI420UV_Width/Height` 和 `AllocFrame` 中都能看到。

### 1.4 颜色转换

上游 `DVideoColor.cpp` 的 BT.601 limited range：

```text
Y = (66R + 129G + 25B + 0x1080) >> 8
U = (112B - 74G - 38R + 0x8000) >> 8
V = (112R - 94G - 18B + 0x8000) >> 8
```

注意：

- 输入是 0-255 的 R/G/B，输出 Y 约 16-235，U/V 约 16-240。
- U/V 的公式已经包含 +128 偏置。
- JPEG（full range）使用另一组系数，见 `RGBToYJ/UJ/VJ`。
- BT.709 的 YUV→RGB 系数不同。

**一个容易看错的点**：`DYUV2RGB::BT601/BT709/JPEG` 把三个字节写成 **B、G、R** 顺序（第一个输出是蓝色），尽管上方注释把它们标成 R、G、B。常量与 libyuv 的 `YuvPixel` 一致，而那里的第一个输出就是 B。Zig 版因此命名为 `yuvToBgr`，并返回 `[3]u8` 而不是让人猜的指针。

Zig 实现（`src/video/color.zig`）：

- 用 `i32` 中间量，最后 clamp 到 0-255；
- 不用浮点逐像素转换；
- 矩阵是显式参数（`Matrix.bt601_limited` / `bt709_limited` / `bt601_full` / `bt709_full` / `bt601_exact` / `bt709_exact`），因为 limited 与 full 混用会让颜色发灰或过曝；
- `rgbToYuvFor(rgb, matrix)` 用同一个枚举选择 RGB→YUV 方向，避免两个方向用错矩阵；
- 已用 `tools/interop/color_probe.cpp` 在外部 `davidapp/rtcbook` 参考源码上生成 850 条基准向量，与 Zig 实现**逐字节一致**；重新生成需要手工运行外部 harness。

`bt709_full` 与 BT.709 的 RGB→YUV 是**扩展**：上游只实现了 BT.709 limited 的 YUV→RGB。系数来自标准矩阵，按 8 位定点取整；黑/白精确，原色往返误差不超过 3 级。上游 BT.709 limited 的 YUV→RGB 复用了 BT.601 的蓝色系数（2.0 而非 2.112），因此饱和绿/蓝往返最多会低约 12 级；`bt709_limited` 按原样保留以维持 850 条上游基准向量逐字节一致。

**准确性修复（2026-10-25）**：新增 `Matrix.bt601_exact` / `bt709_exact`，用 20 位定点与实数标准矩阵（BT.709 的 B 系数 `2.112`）双向转换，往返误差 ≤1 级。例如 `y=100,u=192,v=128` 时 legacy B=226、exact B=233；纯蓝/纯绿往返由约 243/10 变为 255/0。exact 路径的基准向量由 `tools/color_exact_vectors.py` 独立生成（`src/video/color_exact_vectors.txt`，1372 条），与 Zig 逐字节一致。为避免静默改变课程输出，`src/video/convert.zig` 仍默认 `bt601_limited`；需要更高精度时显式传入 exact 枚举。所有已确认的上游缺陷与有意偏差见 [`../rtcbook/reference-defects.md`](../rtcbook/reference-defects.md)。

BT.601 limited 往返通常有 1-4 级误差，这是 8 位中间量的固有损失，在饱和青色/品红上最明显；测试对此使用容差，对黑场与白场则要求精确。

### 1.5 格式转换

常见布局：

| 格式 | 内存布局 | 每像素字节 |
|------|----------|------------|
| `rgb24` | R,G,B 紧密排列 | 3 |
| BMP `RAW` | B,G,R + 4 字节行对齐，自底向上 | 3 |
| `bgra` | B,G,R,A | 4 |
| `yuy2` | 每 4 字节 `Y0 U Y1 V`，相邻两像素共用色度 | 2 |
| `i420` | 全尺寸 Y 平面 + 1/4 尺寸 U + 1/4 尺寸 V | 1.5 |

I420 的色度是 2x2 下采样：一个 U/V 样本服务 4 个像素。这正是它只有 RGB24 **一半**体积的原因，也是边缘会掉色的原因。

上游 `DVideoFormat::RAWToI420` 是个**空实现**（直接返回空白帧），`I420ToRAW` 按自顶向下写 BGR+padding，与 `DPixelFmt::RAW` 声称的自底向上矛盾。Zig 版（`src/video/convert.zig`）：

```zig
bgr24ToI420(gpa, src, src_stride, width, height)   // 2x2 块平均出色度
 yuy2ToI420(gpa, src, src_stride, width, height)
i420ToRgb24(gpa, src)   // R,G,B 紧密排列，不翻转
 i420ToBgra(gpa, src)   // B,G,R,255
 yuy2ToRgb24(gpa, src, src_stride, width, height)
```

翻转与行对齐交给 `file/bmp.zig`，避免“转换函数顺便帮你翻个图”这种隐式行为。

在 518×292 的样本上实测（`ch02/01_bitmap_viewer -- --roundtrip`）：

```text
i420 size : 226884 bytes (vs 453768 for RGB24, 50.0%)
error     : mean 1.72, max 41 (out of 255)
```

均值误差不到 2 级、最大 41 级，均来自色度下采样，与预期一致。

## 2. 视频帧的生命周期

上游 `DVideoFrame` 是引用计数容器，携带：

| 字段 | 含义 |
|------|------|
| `width` / `height` | 像素尺寸 |
| `lineSize` | 行跨度（stride） |
| `format` | 像素格式 |
| `memType` | `RAW` 或 `CVPixelBuffer` |
| `cts` / `dts` / `pts` | 时间戳 |
| `rotate` | 显示前需要顺时针旋转的角度 |
| `SEI` / `userData` | 附加数据 |

Zig 版（`src/video/frame.zig`）：

```zig
var frame = try Frame.initBlank(gpa, 640, 480, .i420);
defer frame.deinit();

frame.line_size;        // 亮度行跨度
frame.pts;              // std.Io.Timestamp（纳秒）
frame.rotation;         // 显示前需顺时针旋转的角度

const planes = try frame.planes();   // i420 / yv12；带 stride
```

取舍：

- **单所有者，不是引用计数**。上游用原子引用计数跨线程共享帧；这里 `Frame` 拥有存储、按值移动，共享时显式 `copy()` 或把所有权移入队列。少一次分配，也让所有权在类型上可见。
- `line_size` 独立于 `width`，否则无法表示采集设备的行对齐或裁剪。
- 时间戳用 `std.Io.Timestamp`（纳秒），与 `common/time.zig` 一致。上游的 `cts`/`dts` 在第 6 章编解码前不需要区分，因此只存 `pts`。
- `memType`、SEI、`void* userData` 不移植：它们是平台逃生口，应由 `src/video/platform/` 自己持有。
- `nv12`/`nv21` 的色度是交错的，`planes()` 会返回 `error.InterleavedChroma`，因为不存在独立的 U/V 平面。

## 3. 采集

### 3.1 设备枚举与参数

需要获取：

- 设备 ID/名称/位置；
- 支持的格式（分辨率、像素格式、帧率）；
- 当前配置；
- 热插拔事件。

### 3.2 平台接口

| 平台 | 上游 | Zig 计划 |
|------|------|----------|
| Windows | DirectShow (`Common/COMBridge/`) | Media Foundation 或 DirectShow，`@cImport`/`extern` |
| macOS/iOS | AVFoundation (`Common/OCBridge/`) | Objective-C 运行时或 C 桥接 |
| Android | Camera1/Camera2 | NDK Camera2 / AImageReader |
| Linux | 无上游 | V4L2 |

### 3.3 回调与线程

平台回调通常在自己的线程：

- 回调里不要做重活；拷贝/引用帧后投递到处理队列。
- 明确帧内存的生命周期：平台可能在回调返回后复用缓冲区。
- 处理背压：队列满时丢旧帧或丢新帧，不能无限增长。
- 设备热插拔/权限错误要能恢复。

## 4. 渲染

### 4.1 流水线

```text
采集/解码 → 帧队列 → 渲染线程 → 平台表面/纹理
                ↑
           丢帧/同步策略
```

上游 `DRenderQueue`：

- 每个 view（local/remote）一个 `deque<DVideoFrame>`；
- 互斥量 + 条件变量唤醒渲染线程；
- 配置包含目标矩形、镜像、FPS、缩放模式；
- 渲染线程取帧并调用平台渲染。
- **队列无上限**，也没有节奏控制：渲染慢时队列会一直长，延迟无界。

Zig 版（`src/video/render_queue.zig`）：

```zig
var queue = try RenderQueue.init(gpa, 4, .oldest);
try queue.push(io, frame);      // 接管所有权；满了按策略丢帧
if (queue.tryPop(io)) |f| { ... }  // 或在另一个线程里 pop 阻塞等待
```

三个关键决策：

1. **有界队列**：容量固定，内存与延迟可预测。
2. **显式丢帧策略**：`.oldest`（默认，直播优先低延迟）还是 `.newest`（文件播放，宁晚不丢）。
3. **`Pacer` 用绝对时间表**：每次 `wait` 把 deadline 加一个间隔，而不是“睡完再计时”。粗粒度定时器（Windows 默认 ~15.6 ms）只会造成抖动，不会把平均帧率算错；只有落后超过一个完整间隔时才重新同步，避免补帧突发。

实测（`ch03/01_render_queue`，2 秒）：

```text
config    : queue 4, source 60 fps, render 30 fps, policy oldest, 2 s
duration  : 2009 ms
produced  : 120 frames (59.7 fps)
rendered  : 63 frames (31.4 fps)
dropped   : 57 (oldest 57, newest 0)
in flight: 4 peak post reservations (capacity 4)
latency   : mean 56.9 ms, max 79.0 ms
```

源 60、渲染 30 时丢一半、延迟封顶在一个队列深度内；源与渲染同为 30 时丢帧为 0。换成 `.newest` 后丢帧计数会记在 `newest` 上，最大延迟基本不变。

关于时间与队列的具体取舍（为什么用单调时钟、为什么关闭排空返回 `null` 而取消返回
`error.Canceled`），见 `../zig/cpp-to-zig.md` 的“时间与消息队列”一节。

### 4.2 缩放模式

| 模式 | 行为 |
|------|------|
| `CROP` | 保持宽高比，填满目标，裁掉溢出 |
| `FILL` | 保持宽高比，完整显示，留黑边 |
| `STRETCH` | 拉伸，可能变形 |

（上游注释把 `CROP`/`FILL` 的语义写得容易混淆，移植时以实际绘制代码为准，并在 Zig 中写清定义。）

### 4.3 软件渲染优先

当前默认构建不引入 GUI/OpenGL 依赖：

- 将 I420 转 RGB 后写 PPM/BMP；
- 终端用 ANSI 半块字符做预览；
- 这样可以在 CI 中验证像素、裁剪、旋转、缩放。

这样 CI 与无头环境不依赖窗口系统。可选 native GUI 教学工作台已列入
`doc/architecture/gui.md` 的 G0-G3；`G0-GUI-GATE` 通过后才选择并验证
SDL3/DVUI 或平台原生渲染后端，`G2-GUI-MEDIA` 再接入图像/视频纹理显示。

## 5. BMP 与 AVI

### 5.1 BMP

`DBITMAPFILEHEADER`：14 字节。

| 偏移 | 字段 | 大小 | 说明 |
|------|------|------|------|
| 0 | `bfType` | 2 | `'BM'` = 0x4D42 |
| 2 | `bfSize` | 4 | 文件大小 |
| 6 | `bfReserved1` | 2 | 0 |
| 8 | `bfReserved2` | 2 | 0 |
| 10 | `bfOffBits` | 4 | 像素数据偏移 |

`DBITMAPINFOHEADER`：40 字节，`biHeight` 为正表示自底向上，为负表示自顶向下。24 位 BMP 每行按 4 字节对齐。

**最容易搞反的一点**：自底向上时，**文件里的第一行是图像的底部行**，最后一行才是顶部。不是反过来。测试里的两个断言（写入时底行在前、`rowOffset` 翻转）就是为了锁住这件事。

`518×292` 的 24 位样本：`518*3 = 1554`，对齐后每行 `1556` 字节，像素区 `1556*292 = 454352`，加上 54 字节头正好是文件大小 454406。

Zig 实现（`src/file/bmp.zig`）：

- 只接受 24/32 位、`BI_RGB`；其他位深与压缩方式明确报错，不把调色板数据当成像素读；
- 支持负 `biHeight`（自顶向下），上游 `DBmpFile::Load` 忽略了这个字段；
- `pixelAt` 的 `y` 统一从图像顶部数，行序翻转在内部完成；
- `make24Bitmap` 接受紧凑的自顶向下 RGB，自己负责翻转与行对齐；上游 `Make24BitBitmap` 要求调用方先准备好对齐好的自底向上 BGR，容易用错。

课程 `ch02/01_bitmap_viewer` 输出头部信息、四角像素、ASCII 亮度预览和可选的 PPM。四角像素的用途是：如果行序搞反，左上与左下会互换，一眼就能看出来。已用独立的 Python 实现交叉验证过（`#373737` / `#666666` / `#010101` 三处一致）。

### 5.2 AVI

AVI 是 RIFF 容器：

```text
RIFF 'AVI '
  LIST 'hdrl'  (avih, strl...)
  LIST 'movi'  (00dc/00db 帧数据...)
  idx1         (索引)
```

样本 `testdata/rtcbook/ch03/04_AVIPlayer/example.avi`（829,208 字节，MIT
来源记录见 `testdata/rtcbook/README.md`）实测结构：

| chunk | 内容 |
|-------|------|
| `avih` | 33333 µs/帧（30 fps）、901 帧、2 路流、640×360 |
| `strl` 0 | `vids` / `H264`，`BITMAPINFOHEADER` 640×360、24 bpp、`biSizeImage` 691200 |
| `strl` 1 | `auds`，48000 Hz、2 声道、16 bit |
| `movi` | 2336 个 chunk：`00dc` 视频 901 个，`01wb` 音频 1435 个 |
| `idx1` | 2336 条，每条 16 字节 |

三个容易踩的点：

1. **`idx1` 的偏移是相对 `movi` 这个 fourcc 的**（样本里为 9980），而且指向 chunk **头**，不是负载。少加 4 会错位，少加 8 会把 `00dc` 和长度当成码流。
2. **chunk 长度按 2 字节对齐**，奇数长度后面有一个填充字节，但长度字段不包含它。
3. **`strh.dwLength` 经常是 0**（样本就是），帧数以 `avih.dwTotalFrames` 或 `idx1` 条目数为准。

Zig 实现（`src/file/avi.zig`）：

```zig
var file = try avi.parse(gpa, data);
defer file.deinit();
file.fps();                      // strh 的 rate/scale，回退到 avih
file.frames.len;                 // 优先 idx1，无索引时回退扫描 movi
file.frameData(data, index);     // 借用切片，不拷贝
```

`tools/riff_dump.py` 是一个独立的递归 chunk 打印器，用于校对解析器：

```sh
python tools/riff_dump.py testdata/rtcbook/ch03/04_AVIPlayer/example.avi
```

课程 `ch03/04_avi_player` 输出容器信息与关键帧，并把选中帧拆成 Annex-B NAL 单元：

```text
frame 0   : 6651 bytes at 9992, key frame
  nal 0  : type 7   sps        26 bytes
  nal 1  : type 8   pps        4 bytes
  nal 2  : type 6   sei        672 bytes
  nal 3  : type 5   idr        5935 bytes
```

样本每 250 帧一个关键帧（第 0/250/500/750 帧），符合常见 GOP 配置。**解码**需要 H.264 解码器（第 6 章使用 `third_party/openh264/`），这里只验证容器与帧边界。

## 6. 视频采集

上游第 2 章的 Windows 实现走 DirectShow：`WinDSCamera` 枚举设备，`WinDSVideoCapture` 搭 graph、挂一个自定义 sink filter。Zig 版改用 **Media Foundation Source Reader**：不建 graph、不实现 COM filter，`ReadSample` 直接给帧。

```text
设备 → IMFSourceReader → RGB32(BGRA)/YUY2 → bgraToI420 / yuy2ToI420 → Frame(i420) → 回调
```

接口在 `src/video/capture.zig`，平台实现是 `src/video/platform/windows_mf.zig`：

```zig
const devices = try capture.enumerate(gpa);
defer capture.freeDevices(gpa, devices);

var device = try capture.Capture.open(gpa, devices[0].id, .{ .width = 640, .height = 480, .fps = 30 });
defer device.deinit();

try device.start(onFrame, &state);   // 在采集线程回调
time.sleepMilliseconds(io, 3000);
device.stop();
```

帧是单所有者的：回调拿到 `Frame` 后必须 `deinit`。

**格式协商顺序**：请求尺寸/帧率的 RGB32 → 原生尺寸的 RGB32 → 请求尺寸/帧率的 YUY2 → 原生 YUY2 → 驱动原生格式。读取器上打开了 `MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING`，所以 MJPG 摄像头也能被 MF 转成 RGB32。

本机实测（HP Wide Vision HD Camera）：

```text
device  : [0] HP Wide Vision HD Camera
format  : 640x360 @ 30 fps, driver bgra -> i420
frames  : 28, elapsed 3068 ms, rate 9.1 fps
payload : 9676800 bytes (345600 = 640*360*3/2 per frame)
```

请求的是 640×480@30，驱动给了 640×360@30；实际只有约 9 fps，**驱动时间戳也显示 9 fps**，说明是摄像头在暗光下自己降帧，不是读取循环慢。

四个容易踩的点：

1. **Media Foundation 时间戳单位是 100 ns**，不是纳秒；写进 `Frame.pts` 前乘 100。
2. **RGB32 在内存里是 BGRA**，Alpha 无意义；用 `bgraToI420`，不要按 RGBA 解释。
3. `MF_MT_DEFAULT_STRIDE` 可能是负数，表示自底向上；
   本项目按符号选择 `bgraToI420BottomUp`。缺失时按 `width * 4`（RGB32）或 `width * 2`（YUY2）处理。
4. 摄像头刚打开的几帧常常是全黑（自动曝光尚未稳定）。课程默认保存第 5 帧，可用 `--save-at` 调整。

没有摄像头时：`enumerate` 返回空列表或 `error.NoDevice`，课程打印提示后正常退出，不崩溃。非 Windows 平台由 `platform/stub.zig` 返回 `error.UnsupportedPlatform`，接口仍可编译。

### 6.1 采集 → 有界队列 → 消费

`ch02/04_capture_queue` 把采集回调当作生产者，`video/render_queue.zig` 作为有界缓冲，主线程按固定帧率消费：

```text
采集回调 / 合成线程 --push--> [有界队列, 丢帧] --pop--> 消费（固定 fps，可模拟耗时）
```

回调里把 `frame.pts` 改写为 `time.monotonic(io)`：Media Foundation 的时间戳是流内相对值，不能和本机时钟相减；队列课程要测的是“从采集回调进入队列到被消费”的延迟。

合成模式（无需摄像头）实测，3 秒、源 60 fps、消费 30 fps、每帧模拟 50 ms、容量 2：

| 策略 | 捕获 | 接受 | 丢弃 | 渲染 | 队列峰值 | 延迟 min/avg/max |
|------|------|------|------|------|----------|------------------|
| `oldest` | 181 | 181 | 132（丢旧） | 47 | 2 | 29.7 / 32.9 / 47.4 ms |
| `newest` | 181 | 49 | 132（丢新） | 47 | 2 | 52.4 / 121.5 / 129.2 ms |

两者吞吐相同，但 `newest` 保留的是最早到达的帧，延迟随队列停留时间上升；`oldest` 始终展示最新帧，延迟被容量封顶。这正是实时视频默认丢旧帧的原因。

摄像头模式（9 fps 源、消费端每帧 200 ms）实测：捕获 18 帧、丢 8 帧、渲染 8 帧，延迟 61.8/159.1/187.9 ms，没有随运行时间增长。

## 7. H.264 解码

`ch03/05_avi_decode` 把 AVI 里的 Annex-B 访问单元交给 OpenH264，输出 I420。这是一个 Zig 侧扩展：上游用 OpenCV 的 `VideoCapture`，没有直接调编解码器的代码可对照。

### 7.1 运行时加载，而不是链接

外部参考仓库附带的 `Third/OpenH264/bin/openh264-4.dll` 是 **32 位** 的
（PE32 i386），而 Zig CLI 是 x64，`LoadLibrary` 会返回 193。因此本项目只在
`third_party/` 保存编译 bridge 所需的四个官方头文件和官方 x64 DLL：

| 文件 | 作用 |
|------|------|
| `third_party/openh264/win64/openh264-4.dll` | 官方 2.0.0 x64 构建，源与 SHA-256 见同目录 README |
| `third_party/openh264/include/wels/` | 官方编译头文件，BSD-2-Clause |
| `src/codec/openh264_windows.zig` + `openh264_shim.c` | 校验固定 SHA-256，规范化绝对路径后用受限 `LoadLibraryExA` 加载 |
| `src/codec/h264.zig` | 选择平台后端 |
| `src/codec/openh264_windows.zig` | Zig 侧 `Decoder`，负责分配 I420 帧 |

DLL 只在需要时加载，所以其他课程不依赖它；缺失时课程打印路径提示并正常退出。`build.zig` 会把 x64 DLL 复制到 `zig-out/bin`，exe 旁边的副本优先。

### 7.2 一个头文件陷阱

`codec_api.h` 的 C 视图把 `ISVCDecoder` 定义成“指向虚表的指针”，但 `WelsCreateDecoder` 实际返回的是**对象**，对象的首字段才是 vptr。直接 `decoder->Initialize(decoder, ...)` 会把 vptr 当成函数调用，在 DLL 内部 segfault。正确做法：

```c
void* object = NULL;
WelsCreateDecoder(&object);
const ISVCDecoderVtbl* vtbl = *(const ISVCDecoderVtbl* const*)object;
vtbl->Initialize(object, &param);   // this = object，不是 vtbl
```

这也避免了从 MinGW 编译的 C++ 代码直接调用 MSVC 构建的类接口。

### 7.3 结果

样本 640×360，从关键帧 0 开始解 250 帧（含 B 帧重排序）：

```text
decoded : 250 frames (3 inputs buffered, 3 drained at flush, 0 errors)
elapsed : 820 ms
rate    : 304.8 frames/s
```

解码器不是“输入一帧就立刻出一帧”：前 3 帧会先缓存，`flush` 时补出 3 帧；总图片数仍然等于输入数。课程会分别统计 loop 与 flush 的输出，保存的 PPM 已人工核对为非空图像。

**限制**：输出尺寸必须与 AVI 头的 `strf` 一致（本例 640×360）；本课不处理 B 帧的显示顺序重排，只按解码输出顺序计数。

### 7.4 播放闭环

`ch03/06_avi_playback` 把解码器接到有界队列：后台线程解码并推入队列，主线程按帧率消费。默认两边都按文件帧率（30 fps）运行，120 帧全部显示；加大消费耗时或取消源端限速才能看到丢帧。

| 参数 | 提交 | 解码 | 丢弃 | 渲染 | 队列峰值 | 耗时 | 延迟 min/avg/max |
|------|------|------|------|------|----------|------|------------------|
| 默认 30/30，60 帧 | 60 | 60 | 0 | 60 | 1 | 2044 ms | 0.0 / 0.5 / 28.8 ms |
| 每帧 50 ms，容量 2，120 帧 | 120 | 120 | 56 | 64 | 2 | 4140 ms | 0.0 / 54.9 / 93.0 ms |
| `--decode-fps 0`，容量 4，120 帧 | 120 | 120 | 109 | 11 | 4 | 371 ms | 0.0 / 29.5 / 111.8 ms |

第三行说明了一个常见误区：把文件“尽快解码”并不等于播放。解码器 371 ms 就跑完了，消费者只来得及显示 11 帧。实时播放要么按源帧率限速，要么接受跳帧；两种情况下队列都保证内存与延迟不会无限增长。

## 8. Zig 实现清单

| 模块 | 内容 | 状态 |
|------|------|------|
| `video/format.zig` | 像素格式、矩形、旋转、缩放模式 | ✅ |
| `video/frame.zig` | 帧容器、stride、时间戳、所有权 | ✅ |
| `video/color.zig` | BT.601/709、limited/full、RGB↔YUV | ✅ |
| `video/convert.zig` | BGR24/YUY2 ↔ I420、I420 → RGB24/BGRA | ✅ |
| `video/render_queue.zig` | 有界队列、丢帧策略、帧节奏 | ✅ |
| `file/avi.zig` | AVI/RIFF 解析 | ✅ |
| `video/i420.zig` | copy/crop/scale/rotate/mirror | ✅ |
| `file/bmp.zig` | BMP 读与 24 位写 | ✅ |
| `video/capture.zig` | 采集接口 | ✅ |
| `video/platform/windows_mf.zig` | Media Foundation 后端 | ✅ |
| `video/platform/stub.zig` | 其他平台的占位后端 | ✅ |
| `codec/h264.zig` + `openh264_shim.c` | OpenH264 解码 | ✅ |

## 9. 练习与验收

1. 手算 2×2 的 I420 帧大小；对 3×3 再算一次，验证 ceil 行为。
2. 用 BT.601 系数转换纯红 `(255,0,0)`，与预期 Y/U/V 对比。
3. 实现 `I420Scale` 的最近邻与双线性，比较 4×4 → 2×2 的结果。
4. 实现 `I420Rotate(90)`，验证宽高交换与 U/V 平面尺寸。
5. 解析 `Data/Image/24bit.bmp`，输出 PPM，并与原图对比。
6. 设计有界帧队列：队列满时丢最旧帧，统计丢帧数。
