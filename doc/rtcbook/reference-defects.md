# 参考仓库缺陷与移植偏差登记

> 目的：对上游有对应工程的模块，先把 C++ 的行为（包括错误）逐项记录、复现并留下证据；兼容路径稳定后，再通过新 API 或显式开关做准确性修复。
>
> 最后更新：2026-12-25
> 相关：[`chapter-map.md`](chapter-map.md)、[`../status.md`](../status.md)、[`../rtc/video.md`](../rtc/video.md)
>
> 本文中的 `davidapp/rtcbook/...` 是外部 GitHub 仓库
> <https://github.com/davidapp/rtcbook> 的逻辑路径，不是本仓库目录。映射规则见
> [`external-reference.md`](external-reference.md)。

## 0. 原则

1. **先对齐，再修正**：移植阶段的默认目标是和上游逐字节/逐行为一致。上游的错误先保留，但必须登记。
2. **每项都要有证据**：文件与行号、公式、实测数字、可复现命令。
3. **修复必须显式**：通过新 API、新模式或版本化行为引入；不静默改变已有路径。
4. **兼容基准不追认实现**：`src/video/color_vectors.txt` 等向量由上游 C++ 执行生成，不能为了通过测试而从 Zig 重新生成。
5. **修复必须保留兼容证据**：见第 4 节；不要用修复后的结果覆盖 legacy 基准。

## 1. 状态与严重度

| 状态 | 含义 |
|------|------|
| `matched` | Zig 复现上游行为（包括缺陷） |
| `diverged` | Zig 有意不同，已记录 |
| `latent` | 上游有缺陷，但当前调用路径不会触发 |
| `deferred` | 确认需要修复，但必须等兼容路径和回归基准稳定后处理 |

| 严重度 | 含义 |
|--------|------|
| S1 | 会产生可见/可测的错误结果，或未定义行为 |
| S2 | 边界/低概率问题，或 API 误导 |
| S3 | 外观、文档或便利性问题 |

## 2. 登记表

| ID | 位置 | 类型 | 严重度 | Zig 当前 | 计划 |
|----|------|------|--------|----------|------|
| `U-COLOR-709-B` | `DVideoColor.cpp:106-112` | 数值错误 | S1 | `fixed`（`bt709_exact`） | 已修复 2026-10-25 |
| `U-COLOR-709-G` | `DVideoColor.cpp:109-111` | 系数取整 | S3 | `fixed`（`bt709_exact`） | 已修复 2026-10-25 |
| `U-COLOR-BGR-ORDER` | `DVideoColor.cpp:75-112` | 文档/API 误导 | S2 | `diverged`（命名） | 保持 `yuvToBgr` |
| `U-COLOR-CLAMP255` | `DVideoColor.cpp:121-125` | 负数回绕 | S2 `latent` | `diverged`（正确实现） | 无需兼容 |
| `U-NET-COUNTER` | `DTCPServer.cpp:18-26,181` | 未初始化/UB | S1 | `diverged`（从 1 开始） | 保持修正 |
| `U-UTF8-LENIENT` | `DUTF8.cpp:321-394` | 接受非法 UTF-8 | S2 | `diverged`（严格 RFC 3629） | 保持严格 |
| `U-UTF8-BOUNDS` | `DUTF8.cpp:359-394` | 依赖 NUL 结尾 | S1 `latent` | `diverged`（切片检查） | 保持安全 |
| `U-READBUFFER-BOUNDS` | `DBuffer.cpp:871-921` | release 越界读 | S1 `latent` | `diverged`（返回错误） | 保持安全 |
| `U-HEX-NEWLINE` | `DBuffer.cpp:158-178` | 多余空行 | S3 | `diverged`（默认省略，可选 legacy） | 已修复 2026-10-25 |
| `U-SERVER-SEND-QUEUE` | `DTCPServer.cpp:58-60,344-346` | 行为差异 | S2 | `fixed`（有界 FIFO） | 已修复 2026-10-25 |
| `U-MSGQUEUE-GLOBAL` | `DMsgQueue.cpp:5` | 全局状态 | S2 | `diverged`（实例） | 保持实例 |

## 3. 详细记录

### U-COLOR-709-B：BT.709 limited 的蓝色系数是 2.0，而不是 2.112

**位置**：`davidapp/rtcbook/Common/Video/DVideoColor.cpp:101-112`，函数 `DYUV2RGB::BT709`。

**代码**：

```c
// B = (Y - 16) * 1.164 - U * -2.112   <- 注释里的期望值
*out = DYUV::Clamp((int32_t)(-(u * -128) + y1 + -17544) >> 6);
```

第一行输出的是 **B**（BGR 顺序）。整理后：

```text
B = (y1 - 17544 + 128 * u) >> 6
```

`>> 6` 表示系数以 1/64 为单位，所以实际 U 系数是：

```text
128 / 64 = 2.0
```

**标准值**：

```text
BT.709 limited: B8 = 1.164 * (Y8 - 16) + 2.112 * (U8 - 128)
BT.601 limited: B8 = 1.164 * (Y8 - 16) + 2.018 * (U8 - 128)
```

BT.601 用 `128/64 = 2.0` 近似 2.018，误差约 0.9%，可以接受；BT.709 的 2.112 与 2.0 相差约 5.3%，不再可忽略。G 和 R 行都换成了接近 BT.709 的系数，只有 B 行保留了 601 的 `128`，最合理的解释是复制 BT.601 的 B 行后漏改。

**数值影响**：

| 输入 | U | 上游 B | 标准 B | 误差 |
|------|---|--------|--------|------|
| 纯蓝 | 240 | `2.000 * 112 = 224.0` | `2.112 * 112 = 236.5` | −12.5 |
| 纯绿 | 42 | `2.000 * (-86) = -172.0` | `2.112 * (-86) = -181.6` | +9.6 |

实测（BT.709 limited 往返）：

- 纯蓝 `(0,0,255)` 的 B 回来约 **243**，而不是 255；
- 纯绿 `(0,255,0)` 的 B 回来约 **10**，而不是 0。

**Zig 当前**：`fixed`。`Matrix.bt709_limited` 仍与上游逐字节一致（850 条 `src/video/color_vectors.txt` 全部通过，测试 `bt709 limited round trip stays within the upstream approximation` 保留容差 13 并注明这是上游近似）。

修复落在新枚举值 `Matrix.bt709_exact`：20 位定点、按实数标准矩阵取整（B 系数 `2.112`），系数与生成方法见本节末“修复记录”。`src/video/convert.zig` 的默认路径**未**切换，避免静默改变已有课程输出；需要在课程里对比时显式传 `bt709_exact`。

**修复记录（2026-10-25）**：

| 项 | 修复前（`bt709_limited`） | 修复后（`bt709_exact`） |
|----|------------------------|------------------------|
| 逆变换 B 系数 | `128/64 = 2.0` | `2215014/2^20 ≈ 2.11208` |
| `y=100,u=192,v=128` 的 B | 226 | 233 |
| 纯蓝 `(0,0,255)` 往返 B | 约 243 | 255（≤1 级） |
| 纯绿 `(0,255,0)` 往返 B | 约 10 | 0（≤1 级） |

验证：1372 条独立向量（`tools/color_exact_vectors.py` 生成，4 组各 343 条）逐字节一致；exact 往返误差 ≤1 级。

**修复方案（已完成）**：

1. ~~新增 `Matrix.bt709_exact`~~ → 已新增，B 系数用 20 位定点 `2.112`；
2. ~~新的视频管线默认使用 exact 矩阵~~ → 未切换默认值：`convert.zig` 仍用 legacy，避免静默改变课程输出；exact 为显式选择；
3. ~~用独立的实数矩阵生成 exact 基准向量~~ → `tools/color_exact_vectors.py` 生成 `src/video/color_exact_vectors.txt`，共 1372 条；
4. ~~更新文档~~ → `doc/rtc/video.md`、`doc/status.md`、`README.md` 已同步；
5. 若后续决定替换默认行为，仍需要行为版本号变更与迁移说明。

**测试影响**：修复 `bt709_limited` 本身会让 200 条上游 `bgr709` 向量失败；因此修复应落在新的 exact 路径，legacy 路径继续通过旧向量。

---

### U-COLOR-709-G：BT.709 limited 的 G/R 系数是粗取整

**位置**：`davidapp/rtcbook/Common/Video/DVideoColor.cpp:109-111`。

| 项 | 上游 | 实际值 | 标准值 | 相对误差 |
|----|------|--------|--------|----------|
| G·U | `14/64` | 0.21875 | 0.213 | +2.7% |
| G·V | `34/64` | 0.53125 | 0.533 | −0.3% |
| R·V | `115/64` | 1.79688 | 1.793 | +0.2% |

B 行的问题见 `U-COLOR-709-B`。G/R 的误差通常只有 1-2 级，属于 1/64 定点的正常取整；在 exact 矩阵里应改用更高精度（至少 1/256 或 16 位）的系数。

**Zig 当前**：`fixed`。`bt709_exact` 用 20 位定点同时修正 G/R：G·U `223607/2^20 ≈ 0.21325`、G·V `558796/2^20 ≈ 0.53295`、R·V `1879825/2^20 ≈ 1.79289`。`bt709_limited` 保持原样用于 legacy 对比。

---

### U-COLOR-BGR-ORDER：注释写 RGB，实际写 BGR

**位置**：`davidapp/rtcbook/Common/Video/DVideoColor.cpp:75-112`。

注释把三个输出标成 R、G、B，但代码实际写的是 **B、G、R**（与 libyuv 的 `YuvPixel` 一致）。调用方如果按注释理解，会把蓝色和红色对调。这不是数值误差，而是 API/文档缺陷。

**Zig 当前**：`diverged`（命名层面）：函数叫 `yuvToBgr`，返回 `[3]u8`，测试明确断言 B、G、R 顺序。行为与上游一致，只是名字不再误导。

---

### U-COLOR-CLAMP255：`Clamp255` 对负数会回绕

**位置**：`davidapp/rtcbook/Common/Video/DVideoColor.cpp:121-125`。

```c
DInt32 DYUV::Clamp255(DInt32 v)
{
    return (((255 - (v)) >> 31) | (v)) & 255;
}
```

对 `v = -10`：

```text
255 - (-10) = 265
265 >> 31 = 0
0 | -10 = -10
-10 & 255 = 246
```

所以单独调用 `Clamp255(-10)` 会得到 246，而不是 0。当前 `DYUV2RGB` 走的是 `Clamp`：

```c
DInt32 val = Clamp0(v);
return (DUInt32)(Clamp255(val));
```

先经过 `Clamp0`，所以现有路径是安全的。这是一个 **latent** 缺陷：一旦有人直接调用 `Clamp255`，就会出错。

**Zig 当前**：`clamp255` 用显式 `min/max`，`clamp255(-10) == 0`；测试覆盖负值。

---

### U-NET-COUNTER：`DTCPServer::m_gCounter` 未初始化

**位置**：`davidapp/rtcbook/Common/Net/DTCPServer.cpp:18-26`（构造函数）和 `:181`（首次使用）。

构造函数初始化了 `m_nObjState`、`m_wPort`、`m_backlog`、`m_pRecvSink`、`m_pSendSink`、`m_vecClients`、`m_sendQueue`，但没有初始化 `m_gCounter`。第一次 `cdata.m_id = m_gCounter++` 读到的是栈上的残留值。

**实测**：一次运行得到首个用户 ID `3969727291`。此时客户端按 `--to 1` 单播会正确收到 `send_text -> fail`，因为不存在 ID 1。

**Zig 当前**：`diverged`（修正）：服务端从 1 开始分配。`hello_server.cpp` 在 `Start()` 前显式写 `m_gCounter = 1` 以便测试可复现；这是测试补丁，不是协议差异。记录见 [`hello-protocol.md`](hello-protocol.md) 10.4。

**修复方案**：上游行为是未定义行为，没有可兼容的确定值；保留 Zig 的修正即可。若要做严格的“上游复现”，只能提供一个显式的 `--uninitialized-counter` 调试开关，不进入正常 API。

---

### U-UTF8-LENIENT：`DUTF8::isUTF8` 接受 5/6 字节形式

**位置**：`davidapp/rtcbook/Common/Base/DUTF8.cpp:321-348`（`isUTF8Lead32`）和 `:359-394`（`isUTF8`）。

`isUTF8Lead32` 明确接受：

```c
else if ((c & 0xFC) == 0xF8) return 5;
else if ((c & 0xFE) == 0xFC) return 6;
```

5/6 字节形式在 RFC 3629 中已被禁止。`isUTF8` 也只检查续字节，不拒绝：

- 过长编码（overlong）；
- UTF-16 代理区 `U+D800..U+DFFF`；
- 超出 `U+10FFFF` 的码点。

**影响**：上游会把非法字节序列判为“合法 UTF-8”；如果后续按码点处理，可能得到超出 Unicode 范围的值。

**Zig 当前**：`diverged`（修正）：`src/common/utf8.zig` 严格按 RFC 3629 校验，返回错误原因与字节偏移。记录见 [`chapter-map.md`](chapter-map.md) 第 1 章“移植要点”。

**修复方案**：保持严格校验。若某节课需要演示“上游会接受什么”，可以加一个只读的 `legacyIsUtf8` 辅助函数，明确标注为非标准，不进入正常路径。

---

### U-UTF8-BOUNDS：`isUTF8` 依赖 NUL 结尾

**位置**：`davidapp/rtcbook/Common/Base/DUTF8.cpp:359-394`。

循环条件是 `while (*pStart)`，而 `uSize` 只在检查续字节时使用：

```c
if (uCount + i > uSize) { ... }
```

它没有在读取首字节之前检查 `uCount < uSize`。如果调用方传入的缓冲区没有 NUL 结尾，且 `uSize` 小于实际可读长度，首字节读取就可能越过 `uSize`。这是一个 **latent** 内存安全问题。

**Zig 当前**：`diverged`（修正）：API 接收 `[]const u8`，所有读取都在切片边界内；测试覆盖截断序列。

---

### U-READBUFFER-BOUNDS：`DReadBuffer` 只断言，不返回错误

**位置**：`davidapp/rtcbook/Common/Base/DBuffer.cpp:871-921`（以及 `GetAt`/`GetSub` 的 `assert`）。

`ReadUInt8/16/32/64` 直接推进 `m_curPos`，没有检查剩余长度：

```cpp
DByte c = m_buf.GetAt(m_curPos);
m_curPos++;
```

`GetAt`/`GetSub` 只有 `assert`。在 release 构建里 `assert` 被去掉，越界读就是未定义行为。

**Zig 当前**：`diverged`（修正）：`src/common/bytes.zig` 的 Reader 返回 `error.Truncated`/`EndOfBuffer` 一类错误；测试覆盖每个读取函数的短缓冲区。

**修复方案**：保持返回错误的 API。若需要“和上游一样不检查”，应提供一个显式的 unsafe reader，而不是默认路径。

---

### U-HEX-NEWLINE：`ToHexList` 结尾多一个空行

**位置**：`davidapp/rtcbook/Common/Base/DBuffer.cpp:158-178`。

`ToHexList` 每写 `width` 个字节追加一个换行，循环结束后又无条件追加一个：

```cpp
for (...) {
    strRet += buf;                       // "%02X "，带尾随空格
    if (count % width == 0) strRet += D_LINES;
}
strRet += D_LINES;                       // 无条件再来一个
```

因此当数据长度正好是 `width` 的整数倍时，结尾会出现两个换行；否则最后一个不完整行后也会多一个空行。

**Zig 当前**：`diverged`（默认清理）：保留每字节后的尾随空格，默认不复制最后的空行。新增 `DumpOptions.legacy_trailing_newline`（默认 `false`），置 `true` 时在数据长度为 `width` 整数倍的情况下补回第二个换行，用于与上游输出逐字节对照；不完整行两种模式都只有一个换行。测试 `legacy list keeps the upstream trailing blank line` 覆盖三种情况。

---

### U-SERVER-SEND-QUEUE：上游用全局发送队列，Zig 用每连接写互斥

**位置**：`davidapp/rtcbook/Common/Net/DTCPServer.cpp:58-60`（创建 `ServerSend` 队列）和 `:344-346`（`AsyncSend`）。

上游通过 `DMsgQueue` 异步发送：队列是全局注册表（默认容量 500），`PostQueueMsg` 在队列满时返回 2，而 `AsyncSend` 忽略返回值，因此**满队列时丢弃新帧**；一个工作线程按 FIFO 写所有 socket。

**Zig 当前**：`fixed`。`src/protocol/hello_server.zig` 实现了一个服务端范围内的有界 FIFO（容量 500）和一个发送线程：

- `SendQueue.post` 在满时拒绝新帧并累加 `dropped`，与上游“丢新帧”一致；`Server.droppedSends()` 可观测；
- 所有编码帧（回复、点名、群消息）都先入队，由发送线程统一 `writeFrame`；读取仍由每连接读线程负责；
- 关闭顺序：先等所有读线程结束，再停发送线程并清空队列，最后释放 `Client`，避免队列里的指针悬空；
- 与上游仍有差异：队列是**每服务端实例**而不是进程级全局注册表（见 `U-MSGQUEUE-GLOBAL`），满载时写一条 `warn` 日志而不是完全静默。

测试：`send queue is bounded and keeps FIFO order` 断言第 501 帧被拒、`dropped == 1`、FIFO 顺序；活体互通仍通过 `tools/interop/run_live.sh`。

---

### U-MSGQUEUE-GLOBAL：上游消息队列是全局注册表

**位置**：`davidapp/rtcbook/Common/Base/DMsgQueue.cpp:5`。

```cpp
std::map<DHandle, DMsgQueue*> g_id2q;
```

上游用 `name -> queue` 的进程级注册表，创建/查找/退出都依赖全局状态。Zig 的 `src/common/msg_queue.zig` 是实例：自己拥有环形缓冲、计数器和关闭语义，没有进程级可变状态。记录见该文件顶部注释。

**影响**：不是数值错误，而是设计差异；实例模型更容易测试，也避免了同名队列的生命周期问题。

**修复方案**：保持实例模型；如果后续需要与上游 API 一一对应，可在上层加一个显式的 registry，而不是把全局状态塞回底层。

---

## 4. 修复时机与策略

### 阶段 A：继续移植（已完成）

- 目标是完成剩余章节（第 6-10 章）与课程。
- 上游行为优先；新发现的误差继续登记到本文件。
- 不静默修改已有兼容路径；需要新行为时用新名字/新枚举值。

### 阶段 B：准确性修复（已完成，2026-10-25）

1. **冻结兼容基准**：`color_vectors.txt`、协议基准、AVI 样本结果打上 `legacy` 标签；不再从 Zig 重新生成。
2. **颜色**：
   - 新增 `bt709_exact`（以及需要的 `bt601_exact`，如果发现 601 也有可见误差）；
   - 用实数矩阵/独立工具生成 exact 向量；
   - 新管线默认 exact，legacy 保留用于兼容对比；
   - 删除或降级临时扩展（例如当前 `bt709_full` 的定位要重新评估）。
3. **协议/文本**：
   - 保持 UTF-8 严格校验与有界读取；
   - 决定 `ToHexList` 是否提供 legacy 空行选项；
   - `m_gCounter` 继续使用确定初值。
4. **服务端**：
   - 评估有界发送队列；若不做，明确写入 API 差异。
5. **测试**：
   - legacy 向量与 exact 向量分开存放，测试名称明确；
   - 每个修复都有“修复前/修复后”的数值对照。

### 阶段 C：文档与迁移

- 更新本文件的状态列；
- 在 `chapter-map.md` / `video.md` / `README.md` 标注哪些行为已从 legacy 切换；
- 如果有默认行为变化，给出行为版本号与迁移说明。

## 5. 复现与验证

```sh
# 全部测试
zig build test --summary all

# 重新生成上游基准时，在独立克隆的 ../rtcbook 上手工运行
# tools/interop/ 下的 harness；不要用它追认 Zig 实现。

# 颜色向量的覆盖数：850
grep -c '^' src/video/color_vectors.txt
```

当前状态（2026-10-25）：

- `zig build test --summary all`：407/407 通过；
- 850 条上游颜色向量逐字节一致（legacy 路径未改动）；
- 1372 条独立 exact 颜色向量逐字节一致（4 组 × 343：`fwd709`、`fwd601`、`bgr709`、`bgr601`）；
- 本文件登记 11 项：4 项 S1 中 `U-COLOR-709-B` 已修复，`U-NET-COUNTER`/`U-UTF8-BOUNDS`/`U-READBUFFER-BOUNDS` 为有意的安全偏差；`U-COLOR-709-G`、`U-HEX-NEWLINE`、`U-SERVER-SEND-QUEUE` 已修复；其余为 S2/S3 或有意偏差。

阶段 B 修复清单：

| ID | 处理 | 验证 |
|----|------|------|
| `U-COLOR-709-B`、`U-COLOR-709-G` | 新增 `bt601_exact`/`bt709_exact`，legacy 不动 | 1372 条独立向量、往返 ≤1 级 |
| `U-HEX-NEWLINE` | 新增 `legacy_trailing_newline` 开关 | 三种行长情况 |
| `U-SERVER-SEND-QUEUE` | 有界 FIFO（500）+ 发送线程，满则丢新帧 | 容量/FIFO 单测 + 活体互通 |
| `U-NET-COUNTER` | 保持从 1 开始的确定初值 | 既有测试 |
| UTF-8、读取边界、全局消息队列、BGR 命名 | 保持有意偏差 | 既有测试 |

## 6. 无上游源码参考的项目原创实现

以下代码在上游没有对应实现，不能用 850 条颜色向量或协议向量对照。它们不是“上游
错误”，也不是“书中算法复现”。目录标题只用于选择学习主题；具体算法均为项目原创，
除非以后在 [`evidence-policy.md`](evidence-policy.md) 中登记了可核对的正文依据。

| 模块 | 项目来源与实现选择 | 验证 |
|------|------|------|
| `audio/aec.zig` | 目录主题 4.4.1（AEC）+ 项目原创 NLMS 选择 | 合成回声稳态 ERLE 18.6 dB；双讲冻结 1.03 s |
| `audio/ans.zig` + `fft.zig` | 目录主题 4.4.3（ANS）+ 项目原创谱减法选择 | 噪声尾部 −18.2 dB；单位增益可重建 |
| `Matrix.bt709_full` / RGB→YUV BT.709 | 标准 BT.709 矩阵 | 黑/白精确；原色往返 ≤3 级 |
| `file/jpeg.zig` | 目录主题 6.2（JPEG）+ ITU-T T.81 基线选择 | ffmpeg 4:4:4 对照最大差 3；4:2:0 纯红 (254,0,0) |
| `file/mp4.zig` | ISO/IEC 14496-12 | 10 帧 avc1 样本，偏移与时长全部一致 |
| `codec/deflate.zig` | `std.compress.flate` | Python zlib/gzip 双向解压；64 KiB → 2,166 B |
| `rtc/sdp.zig` | 目录主题 7.2.1 + RFC 4566 | Offer/Answer 交集；Opus/PCMU/H264 |
| `rtc/stun.zig` | 目录主题 7.3.1 + RFC 5389 | 40 B 请求 / 44 B 响应；XOR-MAPPED-ADDRESS |
| `rtc/rtp.zig`、`rtcp.zig` | 目录主题 7.4.1/7.4.2 + RFC 3550 | 45 B RTP；76 B RTCP compound |
| `rtc/rtcp_fb.zig` | RFC 4585 / 5104、TWCC 与 REMB draft | NACK/PLI/FIR/REMB/TWCC 往返；224 B compound |
| `rtc/x509.zig` | RFC 5280（最小子集） | 自签名 P-256 证书的生成/解析/验证；OpenSSL `x509 -inform DER` 可解析 |
| `rtc/dtls.zig` | RFC 6347 / 5288 / 4492、TLS 1.2 PRF | RFC 7748 X25519；Python PRF；Node AES-GCM；61 B Finished；分片/重传单测；ECDSA SKE 与 CertificateVerify 签名/篡改拒绝 |
| `rtc/srtp.zig` | RFC 3711 / 5764 / 7714 / 6188 | RFC 3711 附录 B 的 KDF 与 AES-CM keystream 向量；RFC 7714 §16/§17 的 SRTP/SRTCP 128/256 位 GCM 向量；Node SRTCP 与 GCM KDF 向量 |
| `rtc/ice.zig` | RFC 8445 | RFC 公式/优先级；Python 配对优先级；清单状态机 |
| `rtc/turn.zig` | RFC 5766 | 消息往返；ChannelData 填充；长期密钥 |
| `rtc/sctp.zig` | RFC 4960 / 8261 / 8832 | CRC-32c 检查值；分片/重组；gap SACK 往返 |
| `rtc/congestion.zig` | GCC 结构（简化斜率） | 模拟链路收敛；TWCC 桥接 |
| `rtc/pacer.zig` | 漏桶 | 1 Mbit/s 下 1200 B 包间隔 9.6 ms |
| `rtc/jitter_buffer.zig` | 目录主题 8.3 + 项目原创调度表模型 | 固定 vs 自适应对比；迟到/空洞计数 |
| `rtc/recovery.zig` | 目录主题 8.4 + 项目原创 NACK/4+1 XOR FEC | 均匀/突发丢包下的残留与开销 |
| `rtc/pipeline.zig` | 目录主题 9.2 + 项目原创同步有界模型 | 三种丢弃策略的延迟与投递对比 |
| `rtc/metrics.zig` | 目录主题 10.1/10.2 + 项目原创指标模型 | Python 向量的 PSNR/SSIM；会话指标 |

这些模块的“正确性”来自独立推导和合成实验，而不是上游逐字节对照。后续准确性阶段应决定：保留为正式 API、合并进 exact 路径，或删除。
