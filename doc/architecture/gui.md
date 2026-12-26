# GUI 教学工作台设计与选型

> 状态：proposed（2026-12-26；G0 二次复验与三项交互修复复测通过，剩余 Linux 依赖链与依赖策略门禁未通过）
>
> 结论：补充一个**可选、原生、无 webview**的 GUI 教学工作台。默认库、CLI
> 和 `zig build verify` 保持 headless 且不引入 GUI 依赖。`G0-GUI-GATE` 通过前
> 不修改默认构建，也不把某个候选框架写成已采用的依赖。

## 1. 目标与非目标

### 目标

1. 把已有课程从终端文本提升为可观察、可交互的教学工作台，同时保留 CLI 作为
   权威自动化入口。
2. 第一屏是实际工具而非介绍页：章节导航、中央查看区、右侧属性/解释区。
3. 用可视化展示字节、图像、音频波形、视频帧、协议字段、状态机与指标轨迹。
4. 当前主力开发环境 macOS 可以原生运行；Windows、Linux 纳入编译门禁，
   Android/iOS 在宿主打包和真机条件成熟前不承诺运行时。
5. 复用同一套类型化模型和测试向量，不在 UI 里复制解析、算法或协议逻辑。

### 非目标

- 不复刻原书/上游的 Win32、WTL、Tcl/Tk 对话框、像素布局或控件主题。
- 不把 `rtc-zig` 扩成生产级客户端、SFU 管理台或第二套流媒体栈；生产能力仍按
  [`rivulet.md`](rivulet.md) 归 Rivulet。
- 不通过 GUI 增加新的公网服务、账户系统、遥测、云端素材或隐式网络访问。
- 不以静态截图替代行为断言；像素外观不是协议/媒体正确性的证据。

## 2. `nz` 参考结论

调研快照为 `rcrwhyg/nz` commit
`308bc992d52ee9b805e3f31cb629f0473aab4a4d`（2026-12-25）：

- `AGENTS.md`：纯 Zig 核心、平台边界隔离、默认零第三方运行时依赖；禁止
  Tauri / Wry / webview；GUI 放在现代化闸 6/M6。
- `doc/interface-architecture.md`：人类 CLI、机器/AI 和未来 GUI/TUI 都是一等
  视图，共享单一工具模型、参数 schema 与执行特征，不抓取人类帮助文本。
- `spec/TEMPLATE-gui.md` 与 `spec/netwag/README.md`：GUI spec 以可完成工作流、
  类型化契约、非像素验收为约束；**具体 native GUI 技术选型尚未拍板**，早先
  egui 决策已随语言迁移作废。

因此这里借鉴的是边界和工程方法，不是复制一个 `nz` 已采用的 GUI 框架：

1. GUI 是可选的独立宿主，核心模型、协议和媒体算法保持 headless。
2. CLI、机器接口和 GUI 从同一模型派生，禁止解析 CLI 输出或维护第二份参数/状态。
3. 默认构建坚持纯 Zig；第三方 GUI 依赖只有通过明确决策后才能进入独立包。
4. 平台/框架 API 限制在适配层内，不泄漏到 `src/rtc/`、`src/video/`、
   `src/audio/` 和 `src/common/`。
5. 验收以状态转换、契约和可重复输出为主，视觉检查只是补充。

## 3. 候选调研

调研日期为 2026-12-25。版本速查以各项目当时 manifest/README 为准；真正采用时
必须重新核对并固定精确提交或发布版本。

| 候选 | 事实快照 | 优点 | 限制/风险 | 结论 |
|------|----------|------|-----------|------|
| DVUI + SDL3 | DVUI commit `04aa7746...`，manifest `0.6.0-dev`、最低 Zig `0.17.0`，README 标注用 Zig `0.17.0` 测试，MIT；SDL3 zlib，官方支持 Windows/macOS/Linux/iOS/Android，DVUI 默认从锁定源码构建 SDL3 | Zig 原生 API；立即模式适合自定义画布、图表、hex、图片/视频纹理；桌面输入/触控/文件/字体基础完整；两个主许可证宽松兼容 | DVUI 仍是 dev 版本，SDL3 移动端需要宿主工程；二者会新增外部构建依赖；跨平台 CJK 字体策略、完整 IME/文件对话框回归仍需正式化；DVUI 的传递依赖需要逐项许可证审查 | **G0 二次复验与三项修复人工复测通过；保留候选，尚未采用** |
| Capy | commit `fd77077e...`，manifest `0.4.1`、最低 Zig `0.14.1`，MPL-2.0；官方目标是系统原生控件与交叉编译 | 原生控件、体积小、跨平台目标清楚 | 当前 manifest 不匹配 Zig 0.17.1；控件无关的自定义媒体画布与视频纹理路径也需额外验证 | 当前基线不兼容，不进入 G0 原型 |
| 直接调用 OS 原生 API | macOS AppKit/Metal、Windows Win32/Direct2D、Linux Wayland/X11 等 | 最贴合 `nz` 零第三方依赖原则；行为最原生 | 每个平台都要重做窗口、输入、IME、字体、布局和可访问性；会吞掉 RTC 学习主线 | 严格零第三方依赖时的后备路线，不作为首版首选 |
| 浏览器本地 UI | Zig 本地服务 + 浏览器前端 | 跨平台、开发快、WebCodecs/Canvas 方便 | 与“native、无 webview”的参考原则冲突；引入第二套前端工具链和浏览器运行时；容易把教学模型复制到前端 | 不进入当前主线 |
| Tauri / Wry / webview | 内嵌系统 webview | 生态成熟、界面自由 | `nz` 明确禁止；仍引入前后端双层模型、打包和供应链复杂度 | 排除 |

DVUI/SDL3 若被采用，会改变当前“无任何外部 Zig 依赖”的事实，所以它不是自动决定。
`G0-GUI-GATE` 必须在引入依赖前完成供应链接、许可证、离线构建和原型验证，并由用户
明确确认是否接受该依赖。

## 4. 推荐架构

### 4.1 包和依赖边界

```text
rtc-zig 根包（纯 Zig，无 GUI 依赖）
  ├─ src/rtc, src/video, src/audio, src/common, ...  headless 能力
  ├─ src/workspace/（planned）                       类型化工作区模型
  ├─ CLI                                              自动化与冒烟入口
  └─ gui/（planned 独立可选包）                        原生 GUI 宿主
       └─ backend adapter                             DVUI/SDL3 或其他实现
```

- `doc/architecture/gui.md` 只定义边界，当前没有 `gui/` 包或 GUI 可执行文件。
- 根 `build.zig`、根 `build.zig.zon`、默认 `rtc-zig` 可执行文件和
  `zig build verify` 不解析或下载 GUI 依赖。
- `src/workspace/`（名称以达到门禁后的实现为准）只依赖纯 Zig 模型，不导入
  DVUI、SDL3、Objective-C、Win32 或 window system 类型。
- GUI 宿主只通过公开 Zig API 消费核心库；不得 shell 执行 `rtc-zig run` 后
  解析 stdout，也不得把 UI 状态写回协议模块的私有字段。
- `src/rtc/` 等目录保持现有职责。GUI 依赖反向渗入核心模块时，CI/结构检查应失败。

### 4.2 单一模型、多个视图

首个 GUI 切片之前先把 BufferViewer 的行为抽为可复用类型化操作：

- 输入文档：来源、字节所有权、长度、选择区；
- 查询/命令：读取带类型的十六进制、Base64、文本探测、格式切换、导出；
- 输出视图：hex/ASCII、按宽度换行、大小写、偏移、错误信息和状态摘要；
- CLI 与 GUI 调用同一操作层；GUI 不重新实现字节解析，CLI 默认输出保持兼容。

后续课程按同样方式拆为纯操作、状态模型和呈现。一个操作必须显式接受分配器与
所需的 `std.Io`，不依赖全局可变状态。

### 4.3 交互与异步边界

- UI 线程只处理输入、布局和绘制，不直接执行阻塞网络、文件或解码操作。
- 长操作经显式会话/worker 执行，把有界事件送回 UI；需要超时、取消和资源上限。
- 0.17 Windows 后端已知的阻塞读/跨线程 `shutdown` 限制仍适用，不能在 UI 线程
  通过关闭 socket 猜测取消安全；取消路径必须有平台契约和回归测试。
- 媒体帧为单所有者。渲染后端只借用已提交帧或复制到 GPU 纹理；纹理生命周期和
  GPU 完成点显式化。生产者、UI 和渲染队列都设上限，并记录丢弃原因。
- 输入、时钟、文件读取和渲染回调可注入，使模型与交互状态可以在无显示器环境测试。

### 4.4 视觉和工作流

工作台采用紧凑、可扫描的工程工具布局，不做营销式大标题或装饰性卡片：

- 左侧：按章节/主题分组的课程与状态；
- 中央：当前查看/播放区域，保留稳定尺寸、缩放和步进控制；
- 右侧：类型化属性、解释、当前选择对应的原始字节或状态；
- 顶部：打开文件、视图模式、时间/帧步进、暂停/继续等明确命令；
- 底部：状态、事件数、背压/丢帧计数和错误原因。

图标只用于明确命令并提供文本提示；数值用步进/滑杆，模式用分段控制，二值选项
用复选框或开关，集合用菜单。颜色不承担唯一语义，文本不遮住相邻控件。

## 5. 里程碑

| ID | 阶段 | 交付 | 完成条件 |
|----|------|------|----------|
| `G0-GUI-GATE` | 选型与原型闸（二次复验与交互修复复测通过，依赖门禁未通过） | 已用 DVUI + SDL3 隔离原型完成 BufferViewer、动态 I420 播放、ReleaseSafe 二次复验与三项交互修复；验证结果见第 7 节 | 已证明原始 DVUI URL+hash 冷启动、macOS/Windows/Linux 编译、模型与 CLI 一致、640×360@30fps I420、6.7 MB ReleaseSafe、文件对话框、中文 IME 显示、Pause/Resume、剪贴板和缩放抖动修复可行；尚未解决 Linux 两项原始依赖获取与离线重建；用户尚未接受第三方依赖 |
| `G1-GUI-BUFFER` | 教学工作台 v1 | 独立可选 GUI 宿主 + BufferViewer 首个纵向切片 | 打开文件、hex/ASCII、宽度/大小写、选择区、hex/Base64 转换；模型/契约测试与 CLI 共用；macOS 运行时冒烟通过，Windows 编译门禁通过；默认 `zig build verify` 仍不依赖 GUI |
| `G2-GUI-MEDIA` | 图像、视频与音频观察器 | 图像缩放/像素检查；I420/视频帧与时间轴；WAV 波形/播放状态；队列、丢帧与同步指标 | 复用单所有者帧和有界队列；依赖 `M2` 的平台采集/音频能力时明确平台矩阵；无硬件时仍可用合成/文件素材验证；不把软件输出误报为原生播放 |
| `G3-GUI-RTC` | 协议与运行时观察器 | SDP/RTP/RTCP/TURN/SCTP 字段树、事务/状态时间线、拥塞/恢复/指标轨迹 | 使用 `M1` 的类型化模型和注入式会话；断点、步进、错误路径和可重复 fixture；不接生产控制面，不引入第二份协议解析器 |

顺序上，`G0` 可与当前协议基线工作并行，但不得把 GUI 依赖或 UI 事件模型混进
`P1-SCTP` 等协议改动；`G1` 在 `G0` 通过后实施。`G2` 依赖对应平台后端和渲染
所有权边界；`G3` 依赖稳定的类型化会话/模型。移动端只在前述条件以及真实宿主
打包、权限和设备测试具备后单独列出，不由桌面 GUI 的编译检查推定完成。

## 6. 验证与供应链门禁

### G0/G1 验证矩阵

- 模型：纯 Zig 单元测试，与 CLI 共用输入向量；错误路径、截断长度和所有权释放。
- UI 逻辑：用假输入、假时钟、假后端测试选择、命令和事件；不强制真实显示器。
- 编译：macOS、Windows、Linux 的 GUI 宿主交叉/原生编译门禁，单独于核心
  `zig build verify`。
- 运行：当前 macOS 主机启动并完成 BufferViewer 交互冒烟；Windows 原生 CI
  是否具备图形会话要在 G0 实测，不能用编译成功代替。
- 截图：只用于人工复核或后续非阻断视觉回归，不替代数据契约测试。
- 移动端：G0-G1 不承诺 GUI 运行时；无 SDK/设备时保留明确 `planned`。

### 若采用 DVUI + SDL3

1. 固定精确发布版本或 commit 和 package hash，不追 `main`。
2. 在隔离包中声明依赖；根包不因默认构建被拉取。
3. 保存 DVUI、SDL3 及其实际打包传递依赖的 LICENSE/NOTICE；发现不兼容或来源
   不明的代码时停止。
4. 首次获取后验证离线重建；构建步骤不得自行联网。
5. 检查最终二进制是否出现未声明的第三方动态库；OS 平台库列入白名单。
6. 先隔离在 `gui/` 适配层，确认没有 UI/框架类型进入核心公共 API。
7. 若 DVUI 的 0.6 dev API 变动、纹理/输入路径或 CI 成本不可接受，可改选直接
   OS 原生后端，不影响 `G1` 的模型与验收定义。

## 7. G0 试跑结果（2026-12-26）

隔离原型位于临时目录，未写入本仓库根 `build.zig`/`build.zig.zon`。实际构建锁定：

- DVUI commit `04aa7746b356401585a8d82a1026309344adc7cd`，包 hash
  `dvui-0.6.0-dev-AQFJmZ95BAHedGdkgxYisUBqZAdXCMjxn_l6CeNFPnfM`；
- SDL Zig 包 `1.0.12+3.4.18`，上游 SDL `release-3.4.18`，zlib/MIT 兼容；
- 为隔离构建验证关闭 `freetype` 与 `tree-sitter` 可选功能，保留系统文件对话框；
  没有把依赖或修改后的清单写入 `rtc-zig`。

### 已验证

| 项目 | 证据 |
|------|------|
| 纯 Zig 模型 | 隔离探针 `zig build verify --summary all`：`8/8` 步成功；BufferViewer 模型 `4/4`、I420 动画与暂停/恢复时钟 `3/3`；hex 解析错误、Base64 往返、xxd 布局、帧切换与暂停连续性通过 |
| 与现有 CLI 一致 | 同一 64 B 文件样本，GUI 模型输出与 `ch01/01_buffer_viewer`/`xxd` 的 4 行逐字节 `diff` 无差异 |
| macOS 原生运行 | Zig `0.17.1` 原生编译 `36/36` 步成功；SDL 使用 Cocoa + Metal，窗口 `1160×740` 逻辑像素、2× 像素缩放；实际窗口渲染 BufferViewer，字距和列对齐可见 |
| 界面截图人工复核 | 2026-12-26 用户人工查看隔离原型界面截图并确认通过；仅覆盖截图可见布局与内容，不替代系统文件对话框选择、中文 IME 或离线依赖验收 |
| 用户手动交互（首轮） | 2026-12-26 用户实测：正常打开、系统文件对话框 `README.md` 选择/取消通过；合法 hex `Hello` 显示正常；Pause 通过；`pbpaste` 通过；窗口缩放布局不重叠。发现中文 IME 输入显示两个方框、Resume 从头播放、拖动缩放时内容抖动 |
| 用户手动交互（修复复测） | 2026-12-26 用户复测三项修复全部通过：中文 IME 输入字符正常显示；Resume 从暂停帧继续播放；拖动缩放不再出现内容抖动 |
| 纹理路径 | 窗口内 4×4 RGBA `dvui.image` 路径参与渲染冒烟，无纹理/渲染错误 |
| 剪贴板 | `--clipboard-smoke` 调用 SDL 剪贴板写入，退出后 `pbpaste` 读回 `rtc-gui-g0-clipboard` 一致 |
| 窗口生命周期 | 自动冒烟通过 DVUI `refresh` 按时关闭并以退出码 0 结束；连续运行无崩溃 |
| 动态 I420 播放路径 | 640×360、30 fps 合成 I420 流直接调用 DVUI/SDL3 `Texture.updatePlanar`（`yuv420p`，SDL `IYUV`），无每帧 RGBA 转换；6 秒试跑 `shown=690, uploads=176, dropped=4, elapsed_ms=6002`，约 115 次/秒 UI 刷新；截图中 `frame 755 / uploads 754 / dropped 1`，颜色条和移动标记实际显示 |
| Windows 编译 | 最终探针 `zig build -Dtarget=x86_64-windows --summary all`：`36/36` 步成功；这是交叉编译证据，不是 Windows 运行时证据 |
| macOS 动态依赖 | `otool -L` 仅列出系统 Framework/`libSystem`/`libobjc`，没有第三方 `.dylib`；debug 可执行文件约 31 MB |
| ReleaseSafe | 隔离探针 `-Doptimize=ReleaseSafe` 构建 `36/36` 步成功，可执行文件 `6.7 MB`；修复后 6 秒视频冒烟 `shown=708, uploads=180, dropped=0, elapsed_ms=6002`；模型输出约 `516 KB` |
| Linux 源码编译 | `x86_64-linux-gnu` 在隔离临时清单中把 `libxcb`/`libdecor` 两项改为固定源码路径，其余 20 项依赖从真实 Zig 缓存取用，`49/49` 步成功；这是交叉编译证据，不是 Linux 运行时证据 |

### 未通过、问题与待测项

1. **原始依赖冷启动部分通过，离线重建仍需拆分验证。** 在全新 Zig 全局缓存
   和临时 `GIT_CONFIG_GLOBAL`（仅设置 `http.proxy`，不改全局配置）下，原始
   DVUI `git+https` 提交、原始 hash 及 macOS/Windows 所需 lazy deps 冷启动构建
   `36/36` 步成功。此前 `ReadFailed` 是本机代理只写入 URL 级 Git 配置而 Zig
   未使用所致，不是 DVUI hash 错误。离线重建在本机仍因下面的 Linux 依赖问题
   未通过，不能称完整依赖图离线通过。
2. **Linux 原始 URL+hash 链未通过，源码编译通过。** SDL3 的 22 个 Linux lazy
   deps 中 20 个可按原 URL/hash 获取；`libdecor-0.2.5.tar.gz` 当前被 GitLab
   返回 bzip2（且重打包后的 hash 与清单期望不符），`libxcb` 由 `zig fetch` 与
   `zig build` 计算时出现不同 hash。将这两项临时改为固定源码路径后，Linux x64
   交叉编译 `49/49` 通过；但原始依赖获取、Linux 运行和系统库来源仍未验证。
3. **【已关闭】用户首轮交互发现三项已修复并复测通过。**
   - 中文输入出现两个 replacement glyph：DVUI 的默认 Vera 字体无 CJK 字形，
     且库没有自动 Unicode fallback。隔离原型已在 macOS 加载系统
     `Hiragino Sans GB.ttc` 作为 body/heading/title，hex/ASCII 仍保留等宽字体；
     截图中的 `中文字形：你好，RTC` 已实际显示，用户真实输入法复测通过。
   - Resume 从头播放：原因是按钮误调用 `startVideo()` 重置时钟。已引入
     `playback.Clock` 并在单测验证 `start → pause → resumePlayback` 不丢帧；
     用户窗口中复测 Resume 从当前帧继续。
   - 拖动缩放时全部内容抖动：针对 macOS 实时 resize，已将 SDL3 构建参数
     `sdl3-callbacks=false`，日志确认 `version 3.4.18 no callbacks`，拖动期间
     保留上一帧、松手后重新布局；用户复测拖动缩放不再明显抖动。
4. **其他待测项**：真实解码器输出接入、720p/1080p 与 60 fps 压力、音频时钟/
   音画同步、真实图片纹理缩放、GPU 纹理生命周期、DPI 动态变化、Windows 原生
   窗口和打包、移动端宿主。

### 即时模式适配与播放器可行性

从本次原型看，DVUI 的立即模式**适合本项目的教学工作台**，前提是把课程状态留在
类型化模型，而不是依赖控件树保存业务状态：

- **适合**：BufferViewer 的每帧重绘、自定义 hex/ASCII 列、视频画布、波形/图表、
  状态叠加和快速原型；状态变化后调用 `refresh` 即再次推导视图，代码路径短。
- **必须有纪律**：输入/选择/播放状态必须显式建模；每帧代码不能做阻塞网络、
  解码或大分配；动画期间要控制刷新频率，且把 `Texture` 的创建、更新和销毁放
  在 UI 帧生命周期内。复杂表单若需要大量保留状态，需用模型对象或 DVUI 的
  持久化数据 API，不能把临时局部变量当状态。
- **播放器可行**：SDL3 后端支持 `yuv420p` 纹理和 `Texture.updatePlanar`，
  可直接消费项目常用的 I420 三平面，避免每帧 CPU 转 RGBA。建议的播放器边界是
  `解码/采集 worker -> 有界 I420 队列 -> UI 线程按 PTS 取帧 -> Texture.updatePlanar
  -> dvui.image`；音频由 SDL3 音频回调或项目 AudioClock 驱动，再以音频主时钟
  选择/丢弃视频帧。当前验证只覆盖合成帧与纹理路径，尚未接入真实解码器、
  SDL 音频和音画同步。

### 结论

**G0 依赖门禁仍未通过，不批准把 DVUI/SDL3 加入根构建。** 本轮已通过 macOS
冷启动、Windows 交叉编译、Linux 源码编译、动态 I420 播放和 ReleaseSafe；
用户确认系统文件对话框选择/取消、合法 hex 显示、Pause、剪贴板、缩放布局，
以及中文显示、Resume 续播和 resize 抖动三项修复。剩余硬门禁只包括 Linux
原始 URL+hash 链的两项差异、离线重建，以及第三方依赖策略批准。不能把当前原型
误报为已可发布 GUI。

## 8. 下一步

1. 选择是否允许 `rtc-gui` 作为独立可选包接受外部 Zig 构建依赖。若不允许，
   转入纯 OS 原生后端路线；若允许，继续验证固定来源的 URL+hash 与离线冷启动。
2. 对 `libxcb`/`libdecor` 固定源码归档或上游发布包做受控镜像/hash 修正，保持
   manifest URL+hash 可复现；未解决前不把 Linux 构建写为通过原始依赖链。
3. 三项交互修复已由用户复测通过，不再作为 G0 阻塞；跨平台 IME/字体/文件对话框
   回归仍需在 G1 前正式化。
4. 在 G0 清零前不实现 G1；`zig build verify` 继续只覆盖 headless 基线。
