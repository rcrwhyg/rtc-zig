# 第 1 章基础知识：信息、文本与传输

覆盖书籍目录 1.1-1.4 主题，并参考上游 `ch01/`、`Common/Base/`、`Common/Net/`
和 `Common/Protocol/` 的可观察行为。

## 1. 一切皆比特

实时音视频系统处理的全部对象，最终都是字节序列：

| 对象 | 表示 |
|------|------|
| 文本 | 字符编码后的字节 |
| 图像 | 像素分量（RGB/YUV） |
| 音频 | PCM 采样值 |
| 网络包 | 头部 + 负载 |
| 压缩流 | 熵编码后的比特 |

工程的第一个分界线是 **“字节”与“解释”**：同一段字节可以是 UTF-8 文本、I420 图像或 RTP 包。协议、文件格式和 API 决定如何解释。

### 1.1 整数与端序

- 多字节整数在内存中的顺序由 CPU 端序决定。x86/x64 与大多数 ARM 是小端；网络协议传统上使用大端（网络序）。
- 跨端序读写必须显式转换：

```zig
var tmp: [4]u8 = undefined;
std.mem.writeInt(u32, &tmp, value, .big);
const back = std.mem.readInt(u32, &tmp, .big);
```

- 不要把 `@ptrCast` 一个字节切片直接当 `u32`：对齐、端序、越界都不可控。
- 有符号整数的右移、溢出在 Zig 中会检查（Debug/ReleaseSafe）；需要环绕时用 `+%`、`-%`、`*%`。

### 1.2 对齐与填充

C 结构体的 `sizeof` 可能包含 padding。文件格式和网络协议通常要求“紧凑布局、固定偏移”，因此：

- 解析时逐字段读取；
- 只有与 C ABI 交互时才用 `extern struct`；
- 需要精确布局时用 `packed struct`，但注意未对齐访问的性能与可移植性。

### 1.3 十六进制与 Base64

- 十六进制：1 字节 → 2 个字符，适合调试与密钥展示。
- Base64：3 字节 → 4 个字符，适合在文本协议中嵌入二进制。

Zig 标准库：

```zig
const hex = std.fmt.bytesToHex(bytes, .lower);       // [N*2]u8
_ = try std.fmt.hexToBytes(&out, "deadbeef");
const b64 = std.base64.standard.Encoder.encode(&buf, bytes);
```

两个限制（已在 0.17.1 编译测试中验证）：`bytesToHex` / `hexToBytes` 的长度必须是编译期常量；`std.fmt.fmtSliceHexLower/Upper` 已被移除。运行时长度的数据用 `src/common/hex.zig`。

#### 缓冲区的三种呈现

| 形式 | 样式 | 对应 C++ |
|------|------|----------|
| raw | `48656C6C6F` | `DBuffer::ToHexString` |
| list | `48 65 6C 6C 6F ` 每行 16 字节 | `DBuffer::ToHexList` |
| xxd | 偏移 + 分组十六进制 + ASCII 列 | `xxd` 工具常用布局 |

`xxd` 布局值得记住，因为它是排查二进制问题的事实标准：

```text
00000000: 4865 6c6c 6f2c 2052 5443 210a 0000 0000  Hello, RTC!.....
```

- 偏移 8 位小写十六进制，后跟 `": "`；
- 每 16 字节一行，按 **2 字节** 一组，组间一个空格；
- 十六进制区固定 39 列（`16*2 + 7`），不足时用空格填充，后面再跟 2 个空格；
- ASCII 列只显示 `0x20..=0x7E`，其余一律 `.`；
- 行尾没有多余空格。

本项目用 `zig build run -- run ch01/01_buffer_viewer -- --file <path>` 输出该格式，并已与 `xxd` 做过逐字节 `diff` 验证。

#### 解析容错

C++ 的 `DBuffer::IsValidHexStr` 允许十六进制对之间出现空格 / CR / LF / TAB，并要求十六进制字符数为偶数，三种失败原因分别是 Zero Length、Invalid Char、Invalid Length。`common/hex.zig` 的 `validate` 保留这三类结果（并额外把“只有空白”归为 Empty），`decodeAlloc` 按同样规则解码。

## 2. 文本表示

### 2.1 ASCII → GBK

- ASCII：7 位，0x00-0x7F。
- GBK/GB2312：双字节扩展，中文环境历史标准；不是 Unicode。
- GBK 没有内置于 Zig 标准库。需要在以下方案中选择：
  1. 只做 UTF-8 与字节展示（第 1 章推荐起点）；
  2. 码表转换（数据量大）；
  3. 调用平台 API（Windows `MultiByteToWideChar`）。

本项目的 `ch01/02_text_viewer` 采用方案 1：`--encodings` 会明确打印 `GBK : not implemented`，而不是静默地把 GBK 字节当作非法 UTF-8 处理。

### 2.2 Unicode 与 UTF-8

- Unicode 是码点空间（`u21`），UTF-8 是变长编码。
- UTF-8 字节数：
  - 1 字节：`0xxxxxxx`
  - 2 字节：`110xxxxx 10xxxxxx`
  - 3 字节：`1110xxxx 10xxxxxx 10xxxxxx`
  - 4 字节：`11110xxx 10xxxxxx 10xxxxxx 10xxxxxx`
- 常见错误：过度长编码、代理区码点、截断序列、BOM 处理。

Zig：

```zig
const ok = std.unicode.utf8ValidateSlice(s);
const cp = try std.unicode.utf8Decode(s[0..len]);
```

Windows 的 `wchar_t` 是 16 位 UTF-16LE；需要与 UTF-8 互转：

```zig
const wide = try std.unicode.utf8ToUtf16LeAlloc(gpa, utf8);
defer gpa.free(wide);
```

#### 严格校验与错误定位

一个合法的 UTF-8 序列除了“首字节 + 续字节”的形状，还必须满足 RFC 3629 的四条额外约束：

| 约束 | 反例 | 说明 |
|------|------|------|
| 不过长编码 | `C0 80` | 用 2 字节表示 U+0000，应用 1 字节 |
| 不含代理区 | `ED A0 80` | U+D800 不是合法码点 |
| 不超过 U+10FFFF | `F4 90 80 80` | U+110000 |
| 最长 4 字节 | `F8 88 80 80 80` | 2010 年前的 5/6 字节形式 |

`std.unicode.utf8ValidateSlice` 只返回 bool；需要原因时用 `utf8Decode2/3/4`，它们分别返回 `Utf8OverlongEncoding`、`Utf8EncodesSurrogateHalf`、`Utf8CodepointTooLarge`、`Utf8ExpectedContinuation`。

上游 `DUTF8::isUTF8`（`davidapp/rtcbook/Common/Base/DUTF8.cpp`）是教科书式的实现，但有五个可以讨论的缺口：

1. `isUTF8Lead32` 接受 5/6 字节首字节（`F8`/`FC`），RFC 3629 已将其废除；
2. 不检查过长编码；
3. 不检查代理区；
4. `while (*pStart)` 遇到 `0x00` 就停，无法处理含 NUL 的二进制；
5. 边界检查 `uCount + i > uSize` 把“已读字节计数”当成了“当前偏移”。

本项目选择**严格 RFC 3629**，实现放在 `src/common/utf8.zig`。理由：TextViewer 的用途是定位错误字节，宽容解析会让它失去意义。代价是与 C++ 行为不一致，这一点在 `doc/rtcbook/chapter-map.md` 里记为有意偏差。

输出示例（`rtc-zig run ch01/02_text_viewer -- --hex E4BDA0E5A5BD`）：

```text
offset  bytes          codepoint  text
0       E4BDA0         U+4F60     -
3       E5A5BD         U+597D     -
```

字符列只回显可打印 ASCII，其余用 `-`，因此输出不受控制台代码页影响。

### 2.3 文本的长度

- 字节长度 ≠ 字符数 ≠ 显示宽度。
- 协议中的“字符串长度”必须明确是字节数还是码点数。HelloRTC 使用字节数。
- 中文在 UTF-8 中通常 3 字节；GBK 中 2 字节。长度字段错一位，后续字段全部错位。

## 3. 网络编程

### 3.1 协议分层

| 层 | 例子 | 与 RTC 的关系 |
|----|------|----------------|
| 传输层 | TCP、UDP | 信令通常 TCP；媒体通常 UDP |
| 网络层 | IP | NAT、路由、MTU |
| 应用层 | HTTP、WebSocket、RTP、RTCP、STUN | 信令、媒体、NAT 穿透 |
| 安全层 | TLS、DTLS | 信令加密、媒体密钥协商 |

### 3.2 TCP 与 UDP

| 特性 | TCP | UDP |
|------|-----|-----|
| 连接 | 面向连接 | 无连接 |
| 可靠性 | 重传、保序 | 不保证 |
| 边界 | 字节流，需要分帧 | 数据报，保留边界 |
| 拥塞控制 | 内核 | 应用层（RTP/RTCP、GCC） |
| 适用 | 信令、文件、控制 | 实时音视频、游戏 |

TCP 的“粘包/拆包”不是 bug，而是字节流语义。应用层必须定义消息边界：长度前缀、分隔符或固定长度。

### 3.3 Socket 与线程模型

C++ 示例的演进：

1. 阻塞 Socket + 每连接一个线程；
2. `select` 多路复用；
3. Windows IOCP / Linux epoll。

Zig 0.17 把这些抽象进 `std.Io` 的 vtable。课程层面应理解模型，而不是手写 IOCP：

- `std.Io.Threaded`：阻塞调用映射到线程池/阻塞后端；
- `std.Io.Evented` / `Uring` / `Kqueue`：事件驱动后端；
- 业务代码只依赖 `Io`、`Stream`、`Server`。

### 3.4 背压与超时

- 发送快于对端消费 → 内核缓冲区满 → 写阻塞或 `WouldBlock`。
- 必须有：
  - 发送队列上限；
  - 读超时/心跳；
  - 慢客户端淘汰策略；
  - 关闭时的半包处理。

C++ HelloRTC 示例较简单，没有这些保护；Zig 版在实现服务端时应补上。

## 4. HelloRTC 的结构

```text
Client ── TCP ── Server
  │                 │
  │  长度前缀分帧    │
  │  命令字 + 字段   │
  │                 ├─ 客户端表 (id, socket, name)
  │                 ├─ 发送队列
  │                 └─ 广播/单播
```

- 服务端为每个连接分配递增 ID。
- `SETNAME` 后广播 `CNAME`；新成员加入也通过 `CNAME` 通知。
- 文本消息长度使用主机序（历史问题），见 [`../rtcbook/hello-protocol.md`](../rtcbook/hello-protocol.md)。
- 心跳 10 秒一次，主要用于保活演示。

## 5. Zig 实现映射

| 概念 | Zig |
|------|-----|
| 字节缓冲 | `[]u8` + `std.mem.Allocator` |
| 组包/解包 | `src/common/bytes.zig` |
| 十六进制/Base64 | `std.fmt` / `std.base64` |
| UTF-8 | `std.unicode` |
| TCP | `std.Io.net.IpAddress.listen/connect`、`Server.accept`、`Stream` |
| 字节流读取 | `Stream.reader(io, buf)` + `Reader.readSliceAll` |
| 线程 | `std.Thread.spawn` |
| 互斥 | `std.Io.Mutex` |
| 消息队列 | `std.Io.Queue(T)` |
| 时间 | `std.Io.Clock` / `Io.sleep` |

## 6. 当前实现状态

| 模块 | 内容 | 状态 |
|------|------|------|
| `src/common/types.zig` | 基础类型、位操作 | ✅ |
| `src/common/bytes.zig` | 端序读写、长度前缀、截断检测 | ✅ |
| `src/common/net.zig` | TCP 连接、精确收发、分帧、回环测试 | ✅ |
| `src/protocol/hello.zig` | HelloRTC 全部 CS/SC 消息编解码 | ✅ |
| `src/protocol/hello_server.zig` | 多客户端、ID/名字、GETINFO、广播/单播 | ✅ |
| `src/protocol/hello_client.zig` | 同步客户端与消息打印 | ✅ |
| `src/chapters/ch01/*` | HelloWorld、HelloRTC server/client | ✅ |
| `src/common/msg_queue.zig` | 消息队列 | ⬜ |
| `src/common/time.zig` | 计时器封装 | ⬜ |

注意：Windows + Zig 0.17.0 初次实测时发现不支持连接超时/超时读，且跨线程
`shutdown` 不安全；在 Windows + 0.17.1 复测前继续采用同步客户端与协作式服务端
停止。详见 [`../zig/0.17-notes.md`](../zig/0.17-notes.md) 第 15 节。

## 7. 练习与验收

1. 用 `common.bytes.Writer` 生成 `SETNAME("alice")`，与文档中的 8 字节负载逐字节对比。
2. 构造一个声明长度为 100 但只有 3 字节的帧，确认解析返回 `error.Truncated`。
3. 解释为什么 `SENDTEXT` 的文本长度在小端机器上写成 `02 00 00 00`，以及如何在不破坏兼容性的前提下修复。
4. 设计一个每连接读循环：处理正常关闭、半包、超长帧、心跳超时。
5. 给出“线程每连接”和“事件驱动”两种模型的优缺点，并结合 `std.Io` 说明业务代码为何不需要改。
