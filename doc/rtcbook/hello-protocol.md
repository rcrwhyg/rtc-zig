# HelloRTC 协议说明

本文描述第 1 章示例 `HelloRTC` 的线协议。实现位于 `src/protocol/hello.zig`，行为基准是：

- `Common/Protocol/DHelloProtocol.h`
- `Common/Protocol/DHelloServer.h`
- `Common/Protocol/DHelloClient.h`
- `Common/Net/DTCPServer.cpp`（分帧与读取循环）
- `Common/Net/DTCPClient.cpp`（发送与接收循环）

## 1. 传输与分帧

HelloRTC 使用 **TCP**。TCP 是字节流，没有消息边界，因此每个应用层消息都带一个长度前缀：

```text
+----------------+--------------------------+
| payload length | payload                  |
| 4 bytes, BE    | N bytes                  |
+----------------+--------------------------+
```

- `payload length` 是 **大端序**（网络序）的 `u32`。
- 长度值 **不包含** 这 4 字节本身。
- `payload[0]` 是命令字。
- 服务端读取流程（`DTCPServer::ServerLoop`）：先 `SyncRecv(4)`，解析长度，再 `SyncRecv(length)`，最后交给 `Process`。
- 服务端回复同样带 4 字节长度前缀（见 `DHelloServer::ReplyOK/ReplyFail`）。

建议的 Zig 侧防御：

```zig
const len = try reader.readU32();      // big-endian
if (len > max_frame_bytes) return error.FrameTooLarge;
const payload = try reader.readSlice(len);
```

`max_frame_bytes = 64 KiB` 是本项目设置的上限。C++ 示例没有上限，直接信任对端长度。

## 2. 字节序陷阱

协议大部分整数是 **网络序（大端）**，但字符串/缓冲区长度有一个历史例外：

`DGrowBuffer::AddStringA` / `AddBuffer` 直接 `memcpy` 本机 `int`，不调用 `Swap32`；`DReadBuffer::ReadStringA` / `ReadBuffer` 也按本机序读取。

在随书 C++ 示例常见的 x86/x64 平台上，这意味着：

| 字段 | 字节序 | 依据 |
|------|--------|------|
| 分帧长度 | 大端 | 显式 `AddUInt32(..., true)` |
| 命令字 | 1 字节 | — |
| 用户 ID | 大端 | `AddUInt32(id, true)` |
| 名字长度（`SETNAME` / `GETINFO` / `CNAME`） | 大端 | `AddUInt16(..., true)` |
| 文本长度（`SENDTEXT` / `BROADCAST` / `PMSG` / `GMSG`） | **主机序** | `AddStringA` |
| `GETINFO` 元素个数 | 大端 | `AddUInt16(..., true)` |

在本项目中：

- 为了与 C++ 客户端/服务端互通，协议层保留这一行为。
- `common.bytes.Reader/Writer` 提供 `readU32With(.little)` / `writeU32With(.little)`，让调用点显式表达“主机序”。
- 如果将来只互连 Zig 实现，建议引入协议版本并把所有长度统一为大端；这需要同时修改两端，不能悄悄改。

## 3. 命令字

### 3.1 客户端 → 服务端

| 值 | 名称 | 请求 | 回复 |
|----|------|------|------|
| 0 | `HEARTBEAT` | `cmd` | `cmd, result` |
| 1 | `SETNAME` | `cmd, u16 name_len, name` | `cmd, result`；随后服务端广播 `CNAME` |
| 2 | `GETINFO` | `cmd` | `cmd, result, u16 count, count × (u32 id, u16 name_len, name)` |
| 3 | `SENDTEXT` | `cmd, u32 to_id, u32 text_len(主机序), text` | `cmd, result`；若目标存在，服务端向目标发 `PMSG` |
| 4 | `BROADCAST` | `cmd, u32 text_len(主机序), text` | `cmd, result`；服务端向所有客户端发 `GMSG` |

`result`：`0 = HELLO_RESULT_SUCCESS`，`1 = HELLO_RESULT_FAIL`。

### 3.2 服务端 → 客户端

| 值 | 名称 | 负载 |
|----|------|------|
| 101 | `CNAME` | `cmd, u32 id, u16 name_len, name` |
| 102 | `LEAVE` | `cmd, u32 id` |
| 103 | `PMSG` | `cmd, u32 from_id, u32 text_len(主机序), text` |
| 104 | `GMSG` | `cmd, u32 from_id, u32 text_len(主机序), text` |

### 3.3 推送范围

根据 `DTCPServer.cpp`：

- `NotifyNameChange`：向 **所有客户端（包括改名者本人）** 发送 `CNAME`。
- `SendGroupMsg`：向 **所有客户端（包括发送者本人）** 发送 `GMSG`。
- `SendOneLeaveMsg`：向 **除离开者之外** 的客户端发送 `LEAVE`。
- `SendOneMsg`：只向目标客户端发送 `PMSG`。

推送发生在回复之前：`SENDTEXT` 先给目标发 `PMSG` 再给发送者回 `reply`；`BROADCAST` 先向所有人发 `GMSG` 再回 `reply`。客户端不能假设“先收到 reply”。这一点已由活体互通测试确认（见第 10 节）。

客户端 `DHelloClient::HandleRecvBuffer` 对 `CNAME` 的处理是：如果本地已存在该 ID，显示“改名”，否则显示“进入房间”。因此 `CNAME` 同时承担了新成员加入的通知。

## 4. 典型流程

```mermaid
sequenceDiagram
    participant A as Client A
    participant S as Server
    participant B as Client B

    A->>S: SETNAME "alice"
    S-->>A: SETNAME result=0
    S-->>A: CNAME id=A name="alice"
    S-->>B: CNAME id=A name="alice"

    B->>S: SETNAME "bob"
    S-->>B: SETNAME result=0
    S-->>A: CNAME id=B name="bob"
    S-->>B: CNAME id=B name="bob"

    A->>S: GETINFO
    S-->>A: GETINFO result=0 count=2 [(A,"alice"),(B,"bob")]

    A->>S: SENDTEXT to=B "hi"
    S-->>B: PMSG from=A "hi"
    S-->>A: SENDTEXT result=0

    B->>S: BROADCAST "hello all"
    S-->>A: GMSG from=B "hello all"
    S-->>B: GMSG from=B "hello all"
    S-->>B: BROADCAST result=0

    A->>S: (close)
    S-->>B: LEAVE id=A
```

心跳：客户端每 10 秒发送一次 `HEARTBEAT`，服务端回复成功。C++ 示例没有超时踢人逻辑，心跳主要用于保活和演示请求/响应。

## 5. 字节示例

`SETNAME("alice")` 的完整 TCP 字节（大端）：

```text
00 00 00 08               payload length = 8
01                        command = SETNAME
00 05                     name length = 5
61 6c 69 63 65            "alice"
```

`SENDTEXT(to_id=7, "hi")`（x86 主机序文本长度）：

```text
00 00 00 0B               payload length = 11
03                        command = SENDTEXT
00 00 00 07               to_id = 7 (BE)
02 00 00 00               text length = 2 (little-endian)
68 69                     "hi"
```

`GETINFO` 回复（2 个用户）：

```text
00 00 00 18               payload length = 24
02                        command
00                        result = success
00 02                     count = 2 (BE)
00 00 00 01  00 05 61 6c 69 63 65     id=1, "alice"
00 00 00 02  00 03 62 6f 62           id=2, "bob"
```

> 长度计算：`1 + 1 + 2 + (4+2+5) + (4+2+3) = 24`。

## 6. 实现清单

- [x] 命令字与结果码常量
- [x] 4 字节大端分帧/解帧
- [x] 分帧上限与截断检测
- [x] `SETNAME` 编解码
- [x] `GETINFO` 编解码
- [x] `SENDTEXT` / `BROADCAST` 编解码（含主机序文本长度）
- [x] `CNAME` / `LEAVE` / `PMSG` / `GMSG` 编解码
- [x] 服务端客户端表、ID 分配、广播/单播
- [x] 服务端心跳响应
- [x] 客户端定时心跳与重连
- [x] 与 C++ 实现的字节级互通验证（见第 9 节）
- [x] 与 C++ 实现的活体 socket 互通（见第 10 节）

## 7. Zig 0.17 Windows 实现备注

当前实现是**同步验证型**客户端：发送固定序列，然后按预期读取回复。原因不是协议限制，而是 Zig 0.17.0 Windows 网络后端的三个问题（详见 `../zig/0.17-notes.md` 第 15 节）：

1. 连接超时未实现；
2. `operateTimeout` 返回 `ConcurrencyUnavailable`；
3. 另一线程对正在阻塞读的 socket 调用 `shutdown` 会触发 `unreachable`。

因此：

- 客户端不起读线程、不在运行时强行关闭；
- 服务端 `stop` 等待客户端自行断开，不跨线程 shutdown；
- 后续做持续接收的媒体客户端时，需要重新设计为协作式停止或平台专用后端。

## 8. 已知差异与风险

| 问题 | 影响 | 处理 |
|------|------|------|
| 文本长度主机序 | 不同架构互通会错位 | 保留兼容模式；文档明确；未来加版本号 |
| 无分帧上限 | 恶意长度导致巨量分配 | Zig 侧限制 64 KiB |
| 无请求 ID | 无法可靠匹配并发请求/响应 | 第 1 章保持简单；后续信令设计再引入 |
| `CNAME` 兼任“加入通知” | 语义不纯 | 保留行为，课程中解释 |
| 名字长度 `u16`、ID `u32` | 无显式校验 | Zig 侧编码前检查上限 |
| `ReplyOK(GETINFO)` 从不被调用 | 不存在“只有 2 字节的 GETINFO 回复” | 解码器以长度判断，不假设布局 |

## 9. 与 C++ 实现的互通验证

协议已与上游 C++ 代码做过**字节级对照**。验证方式不是重写一份 C++，而是直接编译上游的字节工具，让它自己产生字节。

### 9.1 为什么不用 MSVC

本机没有安装 Visual Studio 的 C++ 工具集，且 `davidapp/rtcbook/ch01/03_HelloRTC` 是 WTL 图形程序，无法无头运行。因此用 Zig 自带的 clang 编译一个**命令行编解码器**：

| 文件 | 作用 |
|------|------|
| `tools/interop/hello_codec.cpp` | 调用上游 `DGrowBuffer` / `DReadBuffer`，按 `DHelloClient.h`、`DHelloServer.h`、`DTCPServer.cpp` 的调用顺序组装与解析 |
| `tools/interop/compat/prelude.h` | 让上游代码在 MinGW 下编译：先引入系统头，再临时定义 `_MSC_VER` 使 `DConfig.h` 选中 `DConfig_Win.h` |
| `tools/interop/compat/SDKDDKVer.h` | `DConfig_Win.h` 需要 MSVC SDK 的这个头，这里提供最小替身 |

上游 `DConfig.h` 只认 `_MSC_VER` 判定 Windows。全程定义该宏会破坏 MinGW 系统头文件（`unknwnbase.h` 的 `__uuidof`），所以 `prelude.h` 只定义到 `DConfig.h` 处理完为止。

### 9.2 生成与比对

```sh
zig build test           # 不一致时打印具体向量名与两边字节
```

公开仓库不内置参考源码，因此不再提供 `zig build interop` 目标。需要重新生成时，
把 <https://github.com/davidapp/rtcbook> 单独克隆到 `../rtcbook`，按
`tools/interop/README.md` 手工编译并运行 harness；只把生成出的向量保存到本仓库。

`src/protocol/hello_vectors.txt` 由上游代码生成，`src/protocol/hello.zig` 用 `@embedFile` 嵌入，并在 `encoding matches the upstream C++ implementation byte for byte` 测试里逐字节比较。

反向也验证过：把同一批帧交给上游解析器。

```sh
hello_codec emit              # name=HEX，一行一条消息
hello_codec parse cs 0000...  # 按客户端→服务端方向解析一整帧
hello_codec parse sc 0000...  # 按服务端→客户端方向解析一整帧
```

方向必须显式给出：命令字 0-4 双向共用，回复与请求的命令字相同。

### 9.3 结果

14 条向量全部逐字节一致。

| 类别 | 向量 |
|------|------|
| CS | heartbeat、getinfo、setname（含 3 字节 UTF-8 名字）、sendtext、broadcast、空 broadcast |
| SC | reply（成功/失败）、cname、leave、pmsg、gmsg、getinfo 回复（2 个客户端） |

这次对照确认了三件此前只是推断的事：

1. 分帧长度、ID、名字长度都是大端；
2. **文本长度是主机序**：`cs_sendtext=0000000B 03 01020304 02000000 6869` 中的 `02000000` 是小端 2；
3. `GETINFO` 回复布局是 `cmd + result + u16 count + count*(u32 id + u16 len + name)`。

同时发现并修复了一个真实缺陷：原 `decodeServer` 把所有 CS 命令都当作 `reply`，从不读取 `GETINFO` 回复里的客户端列表。现在提供 `decodeGetInfoReply(payload, storage)`，用调用者提供的数组接收，不给解码器引入分配器。

### 9.4 局限

- 这是**编解码层**互通，不覆盖 TCP 收发的分帧行为、ID 分配与广播语义。这些由第 10 节的活体测试补上。
- 上游 `ReplyOK(GETINFO)` 这条路径实际不会被调用：`DHelloServer::Process` 对 GETINFO 总是发送带列表的回复。因此不存在“只有 2 字节的 GETINFO 回复”这种合法帧。

## 10. 活体 socket 互通

第 9 节比较的是字节数组。本节让上游代码和 Zig 代码真正通过 TCP 对话，覆盖字节层看不到的东西：`recv` 可能只返回半个长度前缀、服务端 ID 分配、CNAME 扇出、GETINFO 名册、PMSG/GMSG 路由、断开后的 LEAVE。

### 10.1 为什么不能直接运行书上程序

`davidapp/rtcbook/ch01/03_HelloRTC` 与 `04_HelloRTC_Win` 都是 WTL 图形程序，本机没有 MSVC 也没有可无头运行的窗口循环。因此保留**上游协议与网络代码**，只把窗口换成控制台。

| 文件 | 方向 | 用到的上游代码 |
|------|------|----------------|
| `tools/interop/hello_live.cpp` | C++ 客户端 → Zig 服务端 | `DGrowBuffer` 组包（调用顺序同 `DHelloClient.h`）；每个服务端帧都再交给 `DHelloClient::HandleRecvBuffer` 解码 |
| `tools/interop/hello_server.cpp` | C++ 服务端 → Zig 客户端 | 真正的 `DTCPServer` + `DHelloServer::Process`，只替换了 GUI |
| `tools/interop/hello_stress.cpp` | 原始 TCP → Zig 服务端 | 逐字节、粘包、未知命令、超限、截断、8 客户端并发 |

```sh
tools/interop/run_live.sh 9100     # 需要手工构建的外部参考 harness
```

### 10.2 场景与结果

场景 1（`hello_live`，两个 C++ 客户端连 Zig 服务端，端口 9100/9102）：

| 检查 | 结果 |
|------|------|
| A/B 依次 `SETNAME`，各自收到 reply 与自己的 `CNAME` | ✅ |
| A 额外收到 B 的 `CNAME` | ✅ |
| `GETINFO` 返回 2 个客户端，ID 与名字正确 | ✅ |
| B → A `SENDTEXT`：A 收到 `PMSG`，B 收到成功 reply | ✅ |
| A `BROADCAST`：A/B 都收到 `GMSG`，且 A 在自己那条 `GMSG` 之后收到 reply | ✅ |
| `HEARTBEAT` reply | ✅ |
| A 断开后 B 收到 `LEAVE(id=A)` | ✅ |
| 所有服务端帧都能被上游 `HandleRecvBuffer` 解码 | ✅ |

服务端分配的 ID 是 1 和 2，与 Zig 单元测试假定的一致。

场景 2（`hello_server`，上游 `DTCPServer` 服务 1 个 Zig 客户端，端口 9101/9103）：

```text
>> SETNAME zig-a      [reply] set_name -> success / [cname] id=1 name=zig-a
>> GETINFO            [info] 1 client(s) id=1 name=zig-a
>> BROADCAST hi       [group] id=1: hi / [reply] broadcast -> success
>> SENDTEXT to 1      [pm] id=1: hi / [reply] send_text -> success
```

### 10.3 异常流量与断连

场景 3（`hello_stress`，直接构造异常字节，端口 9102/9122）全部通过：

| 场景 | 做法 | 期望 | 结果 |
|------|------|------|------|
| A 半包 | `SETNAME` 逐字节发送，每字节间隔 1 ms | 服务端拼出完整帧 | ✅ |
| B 粘包 | `GETINFO` + `HEARTBEAT` 一次 `send` | 两个请求按序处理 | ✅ |
| C 未知命令 | 命令字 99，随后 `HEARTBEAT` | 不回复 99，连接继续可用 | ✅ |
| D 超限帧 | 长度前缀 100000（上限 64 KiB） | 拒绝并关闭，服务端仍可接受新连接 | ✅ |
| E 截断帧 | 声称 100 字节，只发 5 字节后关闭 | 清理连接，不崩溃 | ✅ |
| F 并发 | 8 个客户端先全部连接，再各自改名 | 每人 1 个 reply + 8 个 `CNAME`；`GETINFO` 返回 8；每人收到 `GMSG` | ✅ |

F 场景先发 `GETINFO` 轮询到服务端已接受全部 8 个连接再发名字，否则 `accept` 与 `connect` 的竞态会让先改名的人漏掉后加入者的 `CNAME`。这不是协议问题，而是测试需要与服务端线程对齐。

### 10.4 测试中发现的上游与后端问题

**上游未初始化字段**：`DTCPServer` 的构造函数没有初始化 `m_gCounter`（`DTCPServer.cpp:26-35`），第一次分配到的用户 ID 是栈上的残留值。实测一次得到 `3969727291`，此时客户端按 `--to 1` 发消息会正确地收到 `send_text -> fail`。`hello_server.cpp` 在 `Start()` 前显式写入 `m_gCounter = 1`，让测试可复现。Zig 服务端从 1 开始分配，因此不带该补丁的上游服务端与 Zig 客户端在“按 ID 单播”这一项上不可直接对比；这是上游的未定义行为，不是线协议差异。

**Zig 0.17 的写失败日志**：8 个客户端同时消失时，服务端广播 `LEAVE` 可能写到已经断开的 socket。0.17 的 Windows 后端把 `STATUS_INVALID_HANDLE` / `STATUS_LOCAL_DISCONNECT` 当作 `error.Unexpected`，会先打印一行 NTSTATUS 和完整栈，再返回错误。错误被 `catch {}` 吞掉，服务端继续工作，但日志很吵。Zig 侧现在在第一次写失败时把该客户端标记为 dead，后续广播直接跳过，实测把栈从 4 条降到 1 条；剩余的 1 条是 TCP 无法避免的竞态（对端已关，本端尚未从 `recv` 观察到 EOF）。不关闭跨线程 socket，是因为 0.17 在阻塞读时被另一线程 `close`/`shutdown` 会触发 `unreachable`。

### 10.5 仍未覆盖

- 上游客户端一直是控制台同步客户端，不是原 WTL 程序的完整交互流程。
- 未测试重连与心跳超时踢人（上游本来也没有）。
- 未做长时间运行（小时级）的内存/句柄泄漏观察。
