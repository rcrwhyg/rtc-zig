# C++ 习惯到 Zig 惯用法

这不是 Zig 语法教程，而是移植 `rtcbook` 时最常遇到的对照。原则：**保留行为，重写结构**。

## 1. 总览

| C++ | Zig | 备注 |
|-----|-----|------|
| `class` + 成员函数 | `struct` + 方法 | 默认 public；无构造函数重载，用命名函数 |
| 继承 + `virtual` | 函数指针 / tagged union / vtable | 优先组合与 tagged union |
| RAII 析构 | `defer` / `errdefer` | 显式清理顺序 |
| `std::shared_ptr` | 明确所有权：arena、单一所有者、或引用计数 | 不要默认引入 `Rc` |
| `std::unique_ptr` | 拥有型指针或按值结构 | 需要堆时用 allocator |
| `std::string` | `[]u8` / `[]const u8` | 不保证 NUL；需要时用 sentinel |
| `std::vector<T>` | `std.ArrayList(T)` | 0.17 为无托管，操作传 allocator |
| `std::map` / `unordered_map` | `std.AutoHashMap` / `std.HashMap` | 显式分配器与哈希 |
| 异常 | error union + `try` | 无栈展开；`errdefer` 清理 |
| 模板 | `comptime` / `anytype` / 泛型函数 | 编译期执行 |
| 宏 | `inline fn` / `comptime` | 避免文本替换 |
| `nullptr` | `null` + `?T` | 可选类型必须显式解包 |
| C 风格 cast | `@intCast` / `@ptrCast` / `@alignCast` | 越界/对齐由运行时安全检查捕获 |
| `std::atomic<T>` | `std.atomic.Value(T)` | 内存序显式 |
| `std::thread` | `std.Thread.spawn` | 显式 join/detach |
| `std::mutex` | `std.Io.Mutex` | `lock(io)` / `unlock(io)` |
| `Sleep(ms)` | `io.sleep(.fromMilliseconds(ms), .awake)` | 不再有全局 sleep |
| `std::chrono` | `std.Io.Clock/Timestamp/Duration` | 时钟显式选择 |
| BSD socket | `std.Io.net` | 地址、监听、连接、流 |
| `fopen/fread` | `std.Io.Dir/File` | 需要 `io` |
| `std::filesystem` | `std.Io.Dir.path` | |
| `reinterpret_cast` 结构体 | `std.mem.bytesAsValue/bytesAsSlice` | 注意对齐与端序 |
| C API | `extern` / `@cImport` | 结构体用 `extern struct` |

## 2. 所有权：最重要的差异

C++ 的 `DBuffer` 是引用计数。Zig 版先采用“单一所有者 + 借用切片”：

```zig
// 拥有
const owned: []u8 = try gpa.alloc(u8, 16);
defer gpa.free(owned);

// 借用（不释放）
fn parse(payload: []const u8) !u32 { ... }
```

跨线程传递时，所有权必须明确：

| 场景 | 方案 |
|------|------|
| 进程生命周期 | `init.arena.allocator()` |
| 单线程临时数据 | `init.gpa` + `defer free` |
| 队列传递 | 发送方分配，接收方释放；文档写明 |
| 多所有者 | 自己实现引用计数，或用 `std.atomic.Value(usize)` |
| 只读共享 | `[]const u8` + 生命周期覆盖使用期 |

不要用“全局分配器 + 永不释放”来逃避设计。

## 3. 从 `DGrowBuffer` 到 `common.bytes.Writer`

C++：

```cpp
DVoid DGrowBuffer::AddUInt32(DUInt32 i, DBool bNetOrder) {
    if (bNetOrder) i = DXP::Swap32(i);
    m_cache.SetSub(m_cachepos, (DByte*)&i, 4);
    ...
}
```

Zig：

```zig
pub fn writeU32With(self: *Writer, value: u32, endian: Endian) !void {
    return self.writeIntValue(u32, value, endian);
}

fn writeIntValue(self: *Writer, comptime T: type, value: T, endian: Endian) !void {
    var tmp: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &tmp, value, endian);
    try self.list.appendSlice(self.gpa, &tmp);
}
```

差异：

- 端序是参数，不是布尔开关。
- 分配失败是错误，不是静默。
- 没有内部固定缓存和链表；`ArrayList` 负责增长。
- 调用方通过 `finish()` 接管内存。

## 4. 从 `DReadBuffer` 到 `common.bytes.Reader`

C++ 的 `ReadUInt32` 不检查剩余长度；Zig 版必须检查：

```zig
fn ensure(self: *const Reader, count: usize) ReadError!void {
    if (count > self.buf.len - self.pos) return error.Truncated;
}
```

调用方：

```zig
var r = bytes.Reader.init(payload, .big);
const cmd = try r.readU8();
const id = try r.readU32();
const text = try r.readStringU32(); // 越界 => error.Truncated
```

## 5. 虚函数与回调

C++ 的 `DTCPServerSink` 用虚函数接收事件。Zig 有三种选择：

### 5.1 函数指针（最简单）

```zig
pub const Sink = struct {
    ctx: *anyopaque,
    on_recv: *const fn (ctx: *anyopaque, stream: *std.Io.net.Stream, payload: []const u8) void,
};
```

### 5.2 tagged union（事件种类固定）

```zig
pub const Event = union(enum) {
    listening: u16,
    new_conn: std.Io.net.Socket.Handle,
    recv: []const u8,
    closed,
};
```

### 5.3 vtable（需要多实现）

```zig
pub const VTable = struct {
    on_recv: *const fn (self: *anyopaque, payload: []const u8) void,
    deinit: *const fn (self: *anyopaque) void,
};
```

课程优先 5.1 或 5.2；接口稳定后再上 vtable。

## 6. 错误处理

C++：

```cpp
DBuffer buf = client.SyncRecv(4, &res);
if (res > 0) { ... }
else if (res < 0) { ... }
```

Zig：

```zig
const header = try recvExact(stream, io, 4); // error.EndOfStream / error.ConnectionReset / ...
```

设计要点：

- 把“对端正常关闭”建模为 `error.EndOfStream`，不要用 0 长度混淆。
- 把“协议错误”建模为独立错误：`error.Truncated`、`error.UnknownCommand`、`error.FrameTooLarge`。
- 资源清理用 `errdefer`：

```zig
const buf = try gpa.alloc(u8, n);
errdefer gpa.free(buf);
try parse(buf); // 失败时自动释放
```

## 7. 字符串与编码

- Zig 字符串字面量是 `*const [N:0]u8`，可退化为 `[]const u8`。
- `[]const u8` 不保证 NUL 结尾。传给 C 函数时：

```zig
const z = try gpa.dupeZ(u8, s);
defer gpa.free(z);
c_function(z.ptr);
```

- Windows 的 `WCHAR` 是 UTF-16LE。使用 `std.unicode`：

```zig
const wide = try std.unicode.utf8ToUtf16LeAlloc(gpa, utf8);
defer gpa.free(wide);
```

- GBK 不在标准库中。第 1 章的 TextViewer 如果要做 GBK，需要：
  1. 只做“展示字节 + UTF-8 校验”，不承诺 GBK 解码；或
  2. 引入码表（体积大）或调用平台 API（Windows `MultiByteToWideChar`）。

## 8. 结构体布局与文件格式

解析 BMP/AVI/MP4 时，不要直接把文件字节 `@ptrCast` 成结构体：

- 对齐、端序、编译器 padding 都可能不同。
- 正确做法是逐字段读取：

```zig
const magic = try r.readSlice(2);
const size = try r.readU32With(.little);
const reserved = try r.readU32With(.little);
```

如果确实要映射 C 结构体（平台 API），使用 `extern struct` 并确认 ABI：

```zig
const Header = extern struct {
    magic: u16,
    size: u32,
};
```

## 9. 平台与 C 互操作

平台采集/渲染不在 Zig std 中。策略：

1. 在 `src/video/capture.zig` 定义纯 Zig 接口。
2. 在 `src/video/platform/windows.zig` 写 `extern` 声明或 `@cImport`。
3. 用 `callconv(.c)` 声明回调。
4. 把平台句柄包在不透明类型里，不泄漏到上层。
5. 未支持平台返回 `error.UnsupportedPlatform`。

示例：

```zig
const c = @cImport({
    @cInclude("windows.h");
});

pub fn beep() void {
    _ = c.MessageBeep(c.MB_OK);
}
```

注意：

- `@cImport` 会增加编译时间与头文件依赖；能手写 `extern` 就手写。
- COM 接口本质是函数指针表；需要仔细处理 `QueryInterface`/`AddRef`/`Release`。
- 回调必须 `callconv(.c)`，且不能抛 Zig error。

## 10. 宏与常量

C++ 宏：

```cpp
#define HELLO_CS_CMD_HEARTBEAT 0
```

Zig：

```zig
pub const Command = enum(u8) {
    heartbeat = 0,
    ...
};
```

好处：类型安全、可 `switch` 穷尽、可打印。协议常量集中在 `src/protocol/hello.zig`。

## 11. 时间与消息队列

### 11.1 `DTime` / `DTimer` → `common/time.zig`

| C++ | Zig | 说明 |
|-----|-----|------|
| `DTime::GetTicks()` | `time.monotonic(io)` | `std.Io.Clock.awake`，纳秒 |
| `DTime::GetTimeStamp()` | `time.wall(io)` | `std.Io.Clock.real`，Unix 纪元 |
| `DTime::GetTimeStamp_ntp()` | `time.ntp(io)` | 加 2 208 988 800 秒 |
| `DTimer::Start/Stop`（全局下标） | `time.Stopwatch`（实例） | 不再有 30 槽全局表 |
| `DTimer::GetCycleCount()` | 无对应 | CPU 周期不可移植，不再使用 |
| `ClockToNSecond` 等 | `Duration.toNanoseconds` 等 | 无需 `cpuspeed100` 标定 |
| `DTimer::SleepSec` | `time.sleepMilliseconds(io, ms)` | `io.sleep` |

两个坑：

1. **`durationTo` 的参数方向**：`a.durationTo(b)` 返回 `b - a`，不是 `a - b`。写“已过时间”应该是 `start.durationTo(now)`。
2. **单调 vs 墙钟**：超时、帧节奏、延迟统计一律用 `monotonic`；只有要显示或发送给远端的时刻才用 `wall`。墙钟会被 NTP 调整，用它会得到负的延迟。

### 11.2 `DMsgQueue` → `common/msg_queue.zig`

上游是一个**全局名字注册表** + 30 槽全局计时器 + 静态处理函数链表：

```cpp
DHandle q = DMsgQueue::Create("WorkQueue", 100);
DMsgQueue::AddHandler(q, WorkHandler);
DMsgQueue::PostQueueMsg(q, DM_NET_SEND, this, buf.GetBuf());
```

Zig 版不做全局注册表，改为实例：

```zig
const Q = msg_queue.Queue(u32);
var queue = try Q.init(gpa, 100);
defer queue.deinit();

try queue.post(io, item);                    // 满了就阻塞
try queue.tryPost(io, frame) catch |err| ... // 满了返回 error.Full，可丢帧
while (try queue.receive(io)) |item| { ... }  // close 且取空后返回 null
```

关键语义：

| 操作 | 行为 |
|------|------|
| `post` | 队列满时等待；关闭返回 `error.Closed`，任务可被取消 |
| `tryPost` | 不等待容量；满时 `error.Full` 并计入 `dropped` |
| `receive` | 等待元素；**关闭且取空**后返回 `null`，任务可被取消 |
| `close` | 唤醒所有生产/消费者；已缓冲的元素仍会先送出 |

注意 `receive` 在“打开但空”的队列上会一直等待，它不是 `tryReceive`。任务取消会传播
`error.Canceled`，不能与关闭排空返回的 `null` 混为一谈。

并发下 `inFlight()`、`stats()` 是瞬时快照。`in_flight` 计数器在元素**可见之前**
预留，因此包含等待容量的生产者；`peak_in_flight` 是这些预留数量的峰值，可以超过
环形容量。`tryPost` / `tryReceive` 不等待容量或数据，但仍需要短暂获取内部队列锁。

## 12. 测试移植

C++ 的 `Test/` 目录用手写断言。Zig 直接写 `test` 块：

```zig
test "SETNAME layout" {
    const gpa = std.testing.allocator;
    var w = bytes.Writer.init(gpa, .big);
    defer w.deinit();
    try w.writeU8(@intFromEnum(hello.Command.set_name));
    try w.writeStringU16("alice");
    const out = try w.finish();
    defer gpa.free(out);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 5, 'a', 'l', 'i', 'c', 'e' }, out);
}
```

优先测试 **字节布局**，而不只是 encode/decode 往返。往返测试无法发现“两端都错但一致”的问题。

## 13. 迁移检查表

- [ ] 所有权写清楚了吗？
- [ ] 所有外部输入都做了长度/范围检查吗？
- [ ] 错误路径有测试吗？
- [ ] 端序在调用点显式吗？
- [ ] 清理用 `defer`/`errdefer` 了吗？
- [ ] 平台代码被隔离了吗？
- [ ] 是否误用了 C++ 的 0/负值约定？
- [ ] 是否把“引用计数”无意识地变成了内存泄漏？
