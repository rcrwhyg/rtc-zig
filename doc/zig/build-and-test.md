# 构建与测试

## 1. 构建图

`build.zig` 定义的主要顶层步骤：

| 命令 | 作用 |
|------|------|
| `zig build` | 编译并安装 CLI 到 `zig-out/bin/rtc-zig`（Windows 为 `rtc-zig.exe`） |
| `zig build run -- <args>` | 编译并运行 CLI，参数透传 |
| `zig build test` | 运行库与 CLI 的单元测试 |
| `zig build compile-check` | 编译库测试对象但不链接，用于缺少目标 SDK 的移动端 CI 检查 |
| `zig build fmt` | 格式化 `src/` 与 `build.zig` |
| `zig build fmt-check` | 只检查格式，不修改文件 |
| `zig build verify` | 运行测试、格式检查、课程清单和四个平台无关 CLI 冒烟；Windows 另加 H.264 冒烟 |

内部结构：

```text
lib  = addModule("rtc_zig", root=src/root.zig)
exe  = addExecutable(root=src/main.zig, imports={ rtc_zig = lib })
test = addTest(lib) + addTest(exe.root_module)
```

`src/root.zig` 是库的唯一公共入口。新增模块必须在这里 re-export，否则 CLI 与测试不应依赖它。

## 2. 常用命令

```sh
zig version                       # 必须为 0.17.1
zig build verify                  # 默认完成门槛
zig build test --summary all      # 查看每个测试二进制的耗时
zig build run -- list
zig build run -- run ch01/00_hello_world
zig build -Doptimize=ReleaseSafe  # 优化构建
zig build -Dtarget=x86_64-linux   # 交叉编译
zig build -Dtarget=x86_64-windows # 本机非 Windows 时检查 Windows 分支
zig build compile-check -Dtarget=aarch64-linux-android # Android arm64 编译检查
zig build compile-check -Dtarget=aarch64-ios           # iOS arm64 编译检查
```

`--summary all` 会列出编译与运行步骤，排查“测试没跑”时很有用。

## 3. 添加一个模块

1. 在 `src/common/`、`src/protocol/`、`src/video/` 等目录创建文件。
2. 文件内写 `test` 块。
3. 在 `src/root.zig` 的对应分组里 `pub const xxx = @import(...)`。
4. 在 `src/root.zig` 的 `test { ... }` 中调用 `std.testing.refAllDecls(模块)`，确保测试被分析。
5. 运行 `zig build test` 与 `zig build fmt-check`。

示例：

```zig
// src/common/time.zig
const std = @import("std");

pub fn nowMillis(io: std.Io) i64 {
    return std.Io.Clock.Timestamp.now(io, .real).raw.toMilliseconds();
}

// 纯逻辑测试优先；需要 io 的测试再构造 std.Io.Threaded。
test "one millisecond is one million nanoseconds" {
    try std.testing.expectEqual(@as(u64, 1_000_000), std.time.ns_per_ms);
}
```

## 4. 添加一个课程

1. 新建 `src/chapters/chNN/<name>.zig`：

```zig
const Context = @import("../context.zig").Context;

pub fn run(ctx: Context) !void {
    try ctx.stdout.writeAll("lesson output\n");
}
```

2. 在 `src/chapters/registry.zig` 的 `all` 数组注册：

```zig
.{
    .name = "ch01/01_buffer_viewer",
    .title = "Buffer viewer",
    .run = @import("ch01/buffer_viewer.zig").run,
},
```

3. 运行：

```sh
zig build run -- list
zig build run -- run ch01/01_buffer_viewer
```

课程名使用稳定的小写下划线风格，尽量对应上游目录。

## 5. 测试策略

| 层 | 重点 |
|----|------|
| 字节读写 | 精确字节布局、端序、截断、超长 |
| 协议 | 编解码双向、非法命令、长度上限、与文档示例一致 |
| 媒体格式 | 合成最小文件 + 真实小样本；字段偏移与对齐 |
| 队列/线程 | 顺序、关闭、取消、无泄漏；避免依赖 sleep 的脆弱测试 |
| 课程 | 主要验证可运行与关键输出，不把 UI 文本写死 |

测试中不要读取父目录的 `Data/`。需要样本时：

- 用代码合成（推荐，最小且可解释）。
- 或在 `testdata/` 放一个足够小的文件并注明来源与许可证。

### 5.1 与上游 C++ 的基准向量

目前有两组：

| 文件 | 生成器 | 覆盖 |
|------|--------|------|
| `src/protocol/hello_vectors.txt` | `tools/interop/hello_codec.cpp` | HelloRTC 编解码 |
| `src/video/color_vectors.txt` | `tools/interop/color_probe.cpp` | BT.601/709 颜色矩阵 |

它们不是手写的：由上游代码执行后输出，再由 Zig 用 `@embedFile` 嵌入并逐字节比较。

公开仓库不打包参考 C++ 源码，因此这些向量是已提交的冻结基准。需要重新生成时，
使用外部克隆的 <https://github.com/davidapp/rtcbook> 手工运行
`tools/interop/` harness；不要把参考源码或它的构建目标加入默认构建。

这种模式适用于任何“必须与既有实现字节兼容”的模块（如 Bmp/AVI 文件头、RTP 包）：让参考实现生成基准文件，而不是在 Zig 里手写期望值。详见 `../rtcbook/hello-protocol.md` 第 9 节。

## 6. 格式化与风格

- `zig fmt` 是唯一格式标准；不要手工对齐。
- 提交前运行 `zig build fmt-check`。
- 文档中的代码块也应遵守相同风格，避免复制后无法通过格式化。

## 7. 缓存与清理

Zig 使用全局缓存与项目内 `.zig-cache/`。遇到可疑的增量构建问题时：

```sh
rm -rf .zig-cache zig-out
zig build test
```

Windows PowerShell：

```powershell
Remove-Item -Recurse -Force .zig-cache, zig-out
```

不要提交这两个目录（已在 `.gitignore` 中）。

## 8. 交叉编译与平台代码

- 纯 Zig 模块（字节、协议、文件格式、算法）应能在所有目标上编译。
- 平台采集/渲染模块必须用 `comptime` 分支隔离，未支持平台应给出明确错误，而不是编译失败。
- 非 Windows stub 必须实现公共包装层引用的完整接口；2026-12-25 修复的 WASAPI
  `info` 和 OpenH264 `lastError` 缺口就是这一类回归。
- 交叉编译检查示例：

```sh
zig build -Dtarget=x86_64-linux-gnu
zig build -Dtarget=aarch64-macos
zig build -Dtarget=x86_64-windows
zig build compile-check -Dtarget=aarch64-linux-android
zig build compile-check -Dtarget=aarch64-ios
```

交叉编译不能执行外来目标测试二进制，因此当前主机还必须运行 `zig build verify`。
桌面/服务器目标保留 C/C++ 运行库链接；Android/iOS 编译检查不链接系统 C/C++，
避免 GitHub runner 缺少移动 SDK 时阻塞纯 Zig 核心验证。移动端当前只证明编译，
不表示已经实现原生采集/渲染后端。

## 9. 常见问题

| 现象 | 原因 | 处理 |
|------|------|------|
| `no field or member function named 'net'` | 使用了旧的 `std.net` | 改 `std.Io.net` |
| `expected 2 arguments, found 1` | 少了 `io` | 检查 `lock/sleep/read/write` 签名 |
| `ArrayList.append` 参数错误 | 0.17 是无托管容器 | `append(gpa, item)` |
| 测试数量为 0 | 模块未被分析 | 在 `root.zig` 的 `test` 中 `refAllDecls` |
| 链接/运行找不到 DLL | 平台库未随产物复制 | 先避免外部依赖；必要时在 build 中安装 |
