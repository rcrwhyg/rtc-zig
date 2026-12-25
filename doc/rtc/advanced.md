# 第 6-10 章：编解码、信令、传输、架构与指标

外部 `davidapp/rtcbook` 仓库没有第 5-10 章工程。本文只按已核实的书籍目录主题
组织知识地图，Zig 实验、算法选择、参数和验收方式均为项目原创，不声称复现书籍
正文方案。所有实现都应遵守一条原则：**先做可验证的最小闭环，再增加复杂度**。

## 1. 第 6 章 编解码压缩

### 1.1 文本压缩

- **霍夫曼编码**：按频率构建前缀码；需要码表与位流读写。
- **LZ77/LZ78**：用滑动窗口找重复串。
- **Deflate** = LZ77 + 霍夫曼，支持 fixed/dynamic Huffman、stored block。
- 容器：raw、zlib（带 Adler-32）、gzip（带 CRC-32 与头部）。

Zig：`std.compress.flate` 已支持 raw/gzip/zlib。

实验：

1. 用 `flate.Compress` 压缩一段文本，与 `python -c "import zlib..."` 的输出对比。
2. 自己实现一个只支持 fixed Huffman 的编码器，用标准解码器验证。
3. 统计压缩率与块类型分布。

**Zig 实现**：`codec/deflate.zig` 封装 `std.compress.flate`，提供 raw/zlib/gzip 与 fastest/default/best 的一次性 `compress`/`decompress`；`ch06/01_deflate` 用 64 KiB 重复文本测得 zlib default **2,166 B（3.30%）**、gzip best **2,174 B**，往返一致。Python `zlib.decompress` 能解 Zig 输出；Zig 也能解 Python 生成的 zlib/gzip 样本（176,890 B）。DEFLATE 位流不保证与 zlib 逐字节相同，兼容性以双向解压验证。

### 1.2 JPEG

流程：

```text
RGB → YCbCr → 子采样 → 8×8 DCT → 量化 → ZigZag → 霍夫曼编码
```

解码反向。需要处理：

- SOI/APP0/DQT/SOF0/DHT/SOS/EOI 标记；
- 基线（baseline）与渐进式（progressive）；
- 色度子采样（4:4:4/4:2:2/4:2:0）；
- DC 预测、AC 游程；
- IDCT 与颜色转换。

Zig 标准库没有 JPEG 解码器。第一版先做：

1. 解析标记与尺寸；
2. 解码 baseline、4:2:0；
3. 输出 RGB/PPM。

**Zig 实现**：`file/jpeg.zig` 已覆盖 baseline 8-bit、1/3 分量、4:4:4/4:2:2/4:2:0、RSTn、标准/自定义 Huffman、浮点 8×8 IDCT 和 YCbCr→RGB24。渐进式（SOF2）与算术编码明确返回 `error.Unsupported`。`ch06/02_jpeg_viewer` 用 ffmpeg 生成的 32×32 4:4:4 样本逐像素对照，最大差 3；4:2:0 纯红样本平均为 (254, 0, 0)。

### 1.3 视频编解码

- **H.264/AVC**：NAL 单元、SPS/PPS、I/P/B 帧、宏块、帧内/帧间预测、变换、量化、熵编码（CAVLC/CABAC）、去块滤波。
- **H.265/HEVC**、**VP8/VP9**、**AV1**：更复杂的块划分与预测。
- 实时场景常用：H.264（兼容性）、VP8/VP9（WebRTC）、AV1（更高压缩）。

Zig 方案：

- 第一版只做 **H.264 Annex B 解析**（起始码、NAL 类型、SPS/PPS 提取）；
- 可选通过 C ABI 调用 OpenH264 做编解码；
- 不自己实现完整编码器。

### 1.4 MP4

MP4 是 ISO BMFF 的 box 树：

```text
ftyp
moov
  mvhd
  trak
    tkhd
    mdia
      mdhd
      hdlr
      minf
        stbl
          stsd (avc1/hev1/mp4a...)
          stts/stsc/stsz/stco
mdat
```

要点：

- box = size(4) + type(4) + payload；size=1 时用 64 位 largesize。
- `stbl` 的表把样本映射到时间与文件偏移。
- 分片 MP4（fMP4）用 `moof` + `mdat`，适合流式传输。

**Zig 实现**：`file/mp4.zig` 解析 `ftyp`/`moov`/`trak`/`mdia`/`minf`/`stbl`，读取 `tkhd`/`mdhd`/`hdlr`/`stsd`/`stts`/`stsc`/`stsz`/`stco`/`co64`/`stss`，并展开成扁平样本表。`ch06/03_mp4_info` 对 160×120、10 帧的 `avc1` 样本输出 10 个样本、1 个关键帧，所有偏移都在文件内。分片 MP4（`moof`）尚未支持。

### 1.5 比特率控制

- CBR、VBR、ABR；
- 目标码率、缓冲区模型（VBV/HRD）；
- 实时：根据带宽估计与队列延迟调整分辨率/帧率/量化参数；
- 指标：码率、帧率、QP、丢帧、编码延迟。

### 1.6 音频编解码

- **AAC**：MDCT、心理声学模型、频带编码。
- **Opus**：SILK（语音）+ CELT（音乐），低延迟，WebRTC 默认。
- **MP3**：MDCT + 心理声学，历史格式。

第一版：解析 Ogg/Opus 封装与包边界，解码交给 C 库（如 libopus）。

## 2. 第 7 章 信令与媒体协商

### 2.1 信令

信令负责“谁和谁、用什么格式、走哪条路”。常见通道：WebSocket、HTTP、SIP、MQTT。

设计要点：

- 用户/房间/会话 ID；
- 加入、离开、发布、订阅；
- 能力协商；
- 重连与幂等；
- 鉴权与限流。

### 2.2 SDP

SDP 是文本格式：

```text
v=0
o=- 0 0 IN IP4 127.0.0.1
s=-
t=0 0
m=audio 9 UDP/TLS/RTP/SAVPF 111
a=rtpmap:111 opus/48000/2
a=fmtp:111 minptime=10;useinbandfec=1
m=video 9 UDP/TLS/RTP/SAVPF 96
a=rtpmap:96 VP8/90000
a=ssrc:1234 cname:...
```

Offer/Answer 模型：

1. 一方生成 Offer（媒体行、编解码、方向、ICE 候选、DTLS 指纹）；
2. 另一方生成 Answer（选择交集）；
3. 双方按协商结果建连。

**Zig 实现**：`rtc/sdp.zig` 解析/序列化 `v/o/s/c/t/m/a`，支持 `rtpmap`/`fmtp`、session/media 属性、静态 payload type、Offer/Answer 交集与答案生成。`ch07/02_sdp` 的默认 Offer 选中 Opus、PCMU、H264，并正确排除未声明的 VP8；音频/视频答案端口分别为 5004/5006。

### 2.3 NAT 穿透

| 协议 | 作用 |
|------|------|
| STUN | 发现公网映射地址 |
| TURN | 中继，兜底 |
| ICE | 收集候选、配对、连通性检查，选最优路径 |
| DTLS | 密钥协商（媒体加密，SRTP 的密钥） |

ICE 候选类型：host、srflx、prflx、relay。优先级与配对检查是重点。

**Zig 实现**：`rtc/stun.zig` 覆盖 20 字节头、magic cookie、属性 4 字节对齐、MAPPED-ADDRESS / XOR-MAPPED-ADDRESS（IPv4/IPv6）。`ch07/03_stun` 的请求 40 B、响应 44 B。`buildWithOptions` 追加 MESSAGE-INTEGRITY（HMAC-SHA1，计算前把头部长度截到该属性）与 FINGERPRINT（CRC-32 XOR `0x5354554e`）；`longTermKey` 是 `MD5(user:realm:pass)`，与 RFC 5389 的 `8493fbc5…` 一致。向量由 `tools/ice_turn_vectors.py` 生成。

**ICE**（`rtc/ice.zig`）：SDP 候选解析/序列化；优先级 `(2^24)*type + (2^8)*local + (256-component)`，host 126 / prflx 110 / srflx 100 / relay 0；foundation 按「类型 + 基础 IP + 传输 + 服务器 IP」散列；配对优先级 `2^32*min(G,D) + 2*max(G,D) + (G>D)`；清单按优先级降序，把 reflexive 本地候选换成 base 后剪掉冗余对；每个 foundation 只解冻一对（组件最小、优先级最高），检查成功后解冻同 foundation 的其他对；控制方在带 USE-CANDIDATE 的检查成功后可提名。TCP 候选按 RFC 6544 处理：只有 active↔passive 与 so↔so 可配对（其余组合直接跳过），且本地候选为 passive 的对在剪枝时移除，因为被动侧只应答不发检查。`ch07/07_ice` 实测 4 对（1 对冻结），最终选中 `192.0.2.10:5000`，检查请求 88 B。

**ICE 运行时**（`ch07/21_ice_udp`，真实 UDP 双端）：双方故意都以 controlling 启动，B 的 tiebreaker 更大，因此 `resolveRoleConflict` 返回 `send_487`，B 回 487（ERROR-CODE class 4 / number 87，MI 可验）；A 改发 ICE-CONTROLLED 重试 → 冲突消失，B 回 Success + XOR-MAPPED-ADDRESS，A 看到的 `127.0.0.1:自己的端口` 与套接字一致；B 用 USE-CANDIDATE 提名成功。consent（RFC 7675）每 20 ms 一次，5 轮均 fresh、剩余约 99 ms；停止应答 120 ms 后 `isFresh` 为 false、剩余 −25 ms。篡改 MI 字节 → integrity/fingerprint 均失败；只改 FINGERPRINT 末尾 → integrity 仍过（MI 不覆盖它），fingerprint 失败。

**ICE 重启**（`ice.Session` + `ch07/24_ice_restart`）：RFC 8445 §9 规定重启必须**同时**更换 ufrag 和 password，旧状态（清单、consent）清空，但**角色与 tiebreaker 保留**。`Credentials` 用固定 512 B 存储，`generate` 从 `io.randomSecure` 取 6/18 字节按标准 base64 无填充编码（8/24 字符，正好落在 ice-char 集合内）。`updateRemote` 区分 `initial`/`unchanged`/`restarted`；主动重启会置 `awaiting_remote`，因此对端的应答不会把 generation 加两次。课程实测：gen 0 → 1，旧的 `USERNAME` 与旧 password 的 MESSAGE-INTEGRITY 均被拒，双方 generation 都是 1，角色仍为 controlling/controlled，consent 回到“从未成功”状态，重新检查后再次提名。注意 `-` 不是 ice-char，合法的 password 只能含字母/数字/`+`/`/`。

**ICE-TCP**（`ch07/25_ice_tcp`）：真实 loopback TCP。被动方监听并声明 `typ host tcptype passive`，主动方按 RFC 6544 §4.5 把端口写成 9；本地偏好按 §4.2 的 `2^13*direction-pref + other-pref`（active 6、passive 4），算出的优先级 `2128609279` / `2124414975` 与 RFC 附录 C 完全一致。只有主动侧生成检查（被动侧清单为 0 对），STUN 消息装在 RFC 4571 的 16 位长度前缀帧里（92 B 消息 → 94 B 帧）；被接受的 socket 地址就是 XOR-MAPPED-ADDRESS，会产出一个 peer-reflexive 候选。TCP 检查不需要重传，可靠传输由 TCP 负责。

**TURN**（`rtc/turn.zig`）：复用 STUN 头与属性，实现 Allocate / Refresh / CreatePermission / ChannelBind / Send / Data；ChannelData 头 4 字节、长度不含填充。`ch07/08_turn` 的 Allocate 100 B、响应 72 B（中继 `198.51.100.9:49152`），ChannelData 16 B 载 10 B。

**TURN 中继服务器**（`rtc/turn_server.zig` + `ch07/22_turn_relay`）：状态机不持有 socket，`handle` 返回“回给客户端 / 从哪个 relay socket 发出”的动作。真实 UDP 实测：Allocate 116 B → 84 B（nonce 现在为 24 字符），分配第二个 UDP socket 作为 relay；创建 B 的 permission + channel 0x4001；A→B ChannelData（17 B）、B→A 回到 ChannelData；Send indication 转给 B；C 有 permission 但无 channel，其回包变成 Data indication；无 permission 的 ChannelBind → 403；错误密钥 Refresh → 401；+301 s permission 过期后 ChannelData 被丢；+601 s allocation 过期；Refresh lifetime 0 立即删除。因为 permission 按 **IP** 存储，同机 B/C 共用 `127.0.0.1` 只产生 1 条 permission。Channel 按 RFC 7983/8656 限制在 `0x4000..0x4FFF`；成功 Allocate 的同一事务重传精确重放原响应，占用的 5-tuple 收到不同 Allocate 事务返回 437，Refresh 才是续期入口。

**TURN 认证、配额与端口预留**（`ch07/26_turn_auth`）：除长期凭据外，服务器现在按 USERNAME 查表取每个用户的密钥，nonce 是 24 个 hex 字符的**无状态令牌**（8 位时间戳 + 16 位截断 HMAC），过期返回 438 并附新 nonce（默认 10 分钟）；非 Allocate 请求若 5-tuple 已属于另一个用户返回 **441**；超过 `User.max_allocations` 返回 **486**；不支持的 REQUESTED-TRANSPORT 返回 **442**；未认证返回 **401**（带 REALM + NONCE，无 MI）。`EVEN-PORT` 的 R 位置 1 时，运行时提供主端口 N（偶数）与已绑定的 N+1，服务器回 **RESERVATION-TOKEN**（8 B，由服务器密钥 HMAC 生成）；另一个客户端带该 token 申请分配即得到 N+1，预留默认保留 300 s。

**TURN over TCP**（`rtc/turn_server.zig` + `ch07/27_turn_tcp`，RFC 6062）：控制连接是 TCP，Allocate 带 `REQUESTED-TRANSPORT=6`；`Connect` 只记录 pending 连接并返回 `connection_id`，真正的 TCP 连接由运行时打开，再用 `connectResult(id, ok)` 生成 **CONNECTION-ID** 成功响应或 **447**。客户端在**另一条** TCP 连接上发 `ConnectionBind`，服务器校验 id 仍 pending、用户名与 allocation 一致、且源 5-tuple 不同于控制连接（否则 400），绑定成功后两端原始字节直接互转；pending 连接 30 s 内未绑定则回收。重复 Connect 返回 **446**。STUN over TCP 用头部自带的长度字段分帧（无 RFC 4571 前缀），与 ICE-TCP 的 16 位前缀不同。

**事务缓存**：`turn_server.zig` 对所有已认证请求维护 40 秒、最多 1024 条的缓存，键为 5-tuple、transaction ID、method 与请求指纹。相同事务重放原响应且不重复副作用；Refresh(0) 删除 allocation 后仍可重放；Connect 在 pending 期间收到同事务重传不会再开连接，`connectResult` 完成后重放成功/失败响应。不同请求复用同一 transaction ID 返回 400。

**入站 TCP peer**（`ch07/32_turn_incoming`）：peer 主动连接 TCP relay 地址，服务器在 permission 存在时生成 pending 连接并向控制连接发送 ConnectionAttempt；客户端用第二条 TCP 连接发送 ConnectionBind，随后双向原始字节直接转发。该课程使用真实 loopback TCP，而不是仅调用状态机函数。

**TLS 控制连接**：`rtc/tls_server.zig` 实现最小 TLS 1.2 server，固定 `ECDHE_ECDSA_AES_128_GCM_SHA256`、X25519、P-256 ECDSA-SHA256 证书、完整握手、Finished 校验、AES-GCM 应用记录和 `close_notify`。OpenSSL `s_client -tls1_2 -cipher ECDHE-ECDSA-AES128-GCM-SHA256` 可完成握手并回显应用数据；项目测试把 TURN Allocate 放进 TLS 应用记录验证控制连接。

**边界**：TLS 仅覆盖上述教学配置，不含会话恢复、重协商、ALPN、客户端证书与 TLS 1.3；非长期凭据机制与 SASLprep 也未做。ICE 尚未做 TURN 候选的自动收集与常驻事件循环（检查仍由课程脚本驱动）。SCTP 的 AUTH 密钥管理 chunk（HMAC ID 0）未处理，假设密钥由外部预共享；PMTU 用二分探测而非真实 ICMP 反馈。这些都在 `doc/status.md` 的已知问题表中。

### 2.4 RTP/RTCP/SCTP

- **RTP**：序列号、时间戳、SSRC、负载类型；用于音视频。
- **RTCP**：SR/RR、NACK、PLI/FIR、REMB/TWCC、BYE；用于统计与反馈。
- **SCTP**（over DTLS）：DataChannel，可靠/部分可靠消息。

Zig 实验：

1. 解析/生成 SDP，做 Offer/Answer 交集。
2. 实现 STUN Binding Request/Response（本机回环）。
3. 实现 RTP 包解析与序列号统计。
4. 用模拟丢包验证 NACK/FEC 逻辑。

**Zig 实现**：`rtc/rtp.zig` 解析固定头、CSRC、头扩展、padding 与 payload；`rtc/rtcp.zig` 解析 compound，支持 SR/RR 报告块、SDES CNAME 与 BYE，并生成 SR+SDES。`ch07/04_rtp_rtcp` 的 RTP 包 45 字节（2 个 CSRC + 4 字节扩展），RTCP compound 76 字节（SR 52 + SDES 24）。

`rtc/rtcp_fb.zig` 实现 RTP/AVPF 反馈。五种报文共用 RFC 4585 的反馈头：RTCP 头之后是「发送方 SSRC + 媒体源 SSRC」，FCI 从偏移 12 开始。

| 报文 | PT | FMT | FCI 布局 | 语义 |
|------|----|-----|----------|------|
| Generic NACK | 205 | 1 | PID(16) + BLP(16)，每 4 字节一组 | 请求重传；BLP 第 n 位表示 PID+n+1 也丢失 |
| PLI | 206 | 1 | 空 | 请求一个关键帧，不指定流 |
| FIR | 206 | 4 | SSRC(32) + 序号(8) + 保留(24) | 指定某个 SSRC 立即出关键帧 |
| REMB | 206 | 15 | `REMB` + NumSSRC(8) + exp(6)/mantissa(18) + SSRC 列表 | 接收端报告可用带宽 |
| TWCC | 205 | 15 | base seq(16) + count(16) + ref time(24) + fb count(8) + chunks + deltas | 逐包到达时间 |

几个容易写错的点：

- **NACK 的 BLP 窗口只有 16 个百分点**。PID+17 之后的丢包必须开新的一对，否则对端会重传错误的序号。
- **FIR 的「媒体源 SSRC」必须为 0**，目标流写在 FCI 里；PLI 则相反，媒体源 SSRC 就是目标。
- **REMB 的带宽是 `mantissa << exponent`**，18 位尾数、6 位指数。编码向上取整，避免报告值低于实际请求值。
- **TWCC 是 draft 而不是 RFC**。WebRTC 部署的 `FMT=15` 版本才是这里实现的；RFC 8888 的 CCFB（`FMT=11`，按 SSRC 逐包报告）是标准轨的替代方案，本工程未实现。

TWCC 的 chunk 是 16 位，有两种形式：

- `T=0` 游程块：symbol(2) + run length(13)，适合长串相同状态。
- `T=1` 状态向量块：`S=0` 时 14 个 1 位符号，`S=1` 时 7 个 2 位符号，第一个符号位于第 13 位。

接收增量以 **250 µs** 为单位：小增量用 8 位无符号（最大 63.75 ms），大/负增量用 16 位有符号；第一个增量相对参考时间（单位 64 ms），后续增量相对上一个收到的包。

`ch07/05_rtcp_feedback` 实测：4 个丢包压成 1 个 PID/BLP 对（16 字节，BLP=`0x2005`），PLI 12 字节，FIR 28 字节（2 个目标），REMB 28 字节（1.2 Mbit/s = 150000<<3），TWCC 88 字节承载 60 个包（1.46 B/包），7 个包组成 224 字节 compound。

**SCTP / DataChannel**（`rtc/sctp.zig`）：SCTP 在 DTLS 之上运行，用 12 字节公共头（源/目的端口、验证标签、CRC-32c），端口只用于在同一 DTLS 连接上复用关联。chunk 头 4 字节、按 4 字节对齐。DATA 带 TSN、流 ID、流序号、PPID 与 B/E/U 标志；SACK 的 gap ack 块是**相对 cumulative TSN 的偏移**；INIT/INIT-ACK 携带标签、流数量、初始 TSN 与参数。DCEP 用 PPID 50，OPEN 头 12 字节（类型/通道类型/优先级/可靠性/两个长度）。

`ch07/09_sctp` 实测：INIT 与 INIT-ACK 各 52 字节，COOKIE ECHO 52 字节（cookie 34 字节），DCEP OPEN 22 字节；丢掉 TSN 1002 后 SACK 为 cumulative 1001 + gap `2..2`，重传后 "one"/"two" 按序投递。CRC-32c 标准检查值 `0xE3069283`。

**SCTP 发送端运行时**（`rtc/sctp_runtime.zig` + `ch07/23_sctp_runtime`）：RFC 4960 §7.2 的慢启动/拥塞避免/快速重传/超时崩溃，§6.3.1 的 srtt/rttvar 与指数回退（1–60 s），以及按 TSN 记录的 T3-rtx 队列。实测：MTU 1200 时初始 cwnd 4380，逐 ACK 5580/6780/7980；拥塞避免下 ack 2400 不涨、再 ack 3000 涨到 6200（partial 400）；快速重传后 cwnd=4800、超时后 cwnd=1200。RTO 样本 100/300 ms 都落在 1000 ms 下限，超时回退 1000→2000→4000。三份 SACK（cum 100 + gap 2..2）第三次触发 TSN 101 的快速重传，随后 T3-rtx 再重传一次。

**SCTP AUTH**（`ch07/28_sctp_auth`，RFC 4895）：AUTH chunk 的值为「共享密钥 ID（2 B）+ HMAC 标识（2 B）+ HMAC」，HMAC 标识 1 为 SHA-1（20 B）、2 为 SHA-256（32 B）。HMAC 覆盖**整个 SCTP 包**，计算时把包校验和与 AUTH 的 HMAC 字段置零；因此攻击者即使重算 CRC，“payload 被改”仍返回 `bad_hmac`。密钥表按 ID 查找（支持轮换与删除），未知 ID 返回 `unknown_key`，无 AUTH chunk 返回 `missing`。实测 SHA-1 包 68 B、SHA-256 包 80 B；MAC 由 `tools/sctp_auth_vectors.py` 用 Python `hmac` 独立复算一致。

**Heartbeat、多路径与 PMTU**（`ch07/29_sctp_paths`）：HEARTBEAT-ACK 原样回带 Heartbeat Info 参数。`PathSet` 为每条路径维护独立 RTO 估计，心跳 ACK 用 RTT 更新 srtt，主路径选活动路径中 srtt 最小者；连续 3 次超时则标记路径不可用并切到次优路径，后续心跳可把它重新激活。PMTU 用 4 字节对齐的二分探针：1280 → 1500 只需 6 次探测；若真实上限是 1448，则在 3 次失败后收敛到 1448。`payloadLimit(reserved)` 给出扣除 40 B 封装与 DATA 头后的净负载（AUTH 再占 28 B）。

**RE-CONFIG 扩展**（`ch07/30_sctp_reconfig`，RFC 6525）：新增 Add Outgoing/Incoming Streams（类型 17/18，值为请求序号 + 新流数量 + 保留）。Outgoing SSN Reset Request 携带 Request/Response Sequence 与 Last TSN；`Engine.applyOutgoingReset` 把相关流的 SSN 归零并记录 Last TSN，下一次发送重新从 SSN 0 开始。课程实测：两条消息后 SSN 为 2，复位后回到 0 并再次用 0 发送；响应 `performed`（result 1）；流上限 10+4=14、2+2=4。

**RE-CONFIG 与部分可靠**：RFC 6525 的 OUT-REQ（参数长度 16+2N，chunk 24 B）与 RESP（参数 12，chunk 16 B）编解码；重置后同一流的 SSN 回到 0。FORWARD-TSN（RFC 3758）推进 cumulative TSN，并按 (stream, SSN) 丢弃被放弃的消息——实测 TSN 200/202/203，跳过 201 并放弃 SSN 1，仍投递 `keep` 与 `after`。

**边界**：AUTH、heartbeat、路径集合和简化 PMTU 已在后续小节补齐；当前仍未做
I-DATA、AUTH 密钥管理 chunk（HMAC ID 0）、按路径共享/SACK 统计，以及
Incoming SSN Reset 的完整运行时。

### 2.5 DTLS 与 SRTP 密钥

DTLS 1.2 是 TLS 1.2 的报文格式加上两处改动：记录层多 8 字节（epoch 2 + 序列号 6），握手头多 8 字节（`message_seq` 2 + `fragment_offset` 3 + `fragment_length` 3）。这两处让报文能在 UDP 上乱序、丢包，并支持握手消息分片。

| 层 | 结构 | 长度 |
|----|------|------|
| 记录头 | type(1) + version(2) + epoch(2) + seq(6) + length(2) | 13 B |
| 握手头 | type(1) + length(3) + message_seq(2) + offset(3) + frag_len(3) | 12 B |

cookie 交换：客户端先发空 cookie 的 ClientHello（`message_seq` 0），服务端回 HelloVerifyRequest（seq 0）并带上 cookie；客户端带 cookie 重发（seq 1）。**初始 ClientHello 与 HelloVerifyRequest 不计入握手摘要**，所以 ServerHello 也从 seq 1 开始。

密钥调度（TLS 1.2 PRF = P_SHA256）：

- `pre_master` = X25519(本端私钥, 对端公钥)，32 B
- `master` = PRF(pre_master, "master secret", client_random || server_random)，48 B
- `key_block` = PRF(master, "key expansion", server_random || client_random)
  - AES-128-GCM 的顺序：client_key(16) + server_key(16) + client_iv(4) + server_iv(4)，没有 MAC key

AEAD 记录（RFC 5288 + DTLS）：

- 显式 nonce = epoch(2) || seq(6)，写在密文之前
- nonce = write_iv(4) || 显式 nonce(8)
- AAD = epoch||seq(8) + type(1) + version(2) + 明文长度(2)
- 记录长度 = 8 + 明文 + 16（tag）

`Finished.verify_data` = PRF(master, label, SHA256(握手消息))[0..12]；DTLS 的摘要把 12 字节握手头也算进去。

**Zig 实现**：`rtc/dtls.zig` 覆盖上述结构。`ch07/06_dtls` 实测：ClientHello#0 记录 98 B、HelloVerifyRequest 44 B、带 cookie 的 ClientHello#1 114 B、ServerHello 82 B（套件 0xC02B），Finished 记录 61 B（13 头 + 8 显式 nonce + 24 握手 + 16 tag），翻转 1 bit 返回 `AuthenticationFailed`。验证方式：X25519 用 RFC 7748 向量，PRF 用 `tools/dtls_vectors.py`（Python 标准库），AES-GCM 用 Node `crypto` 对照。

**握手分片与重传**：DTLS 的 12 字节握手头带 `message_seq`、24 位 `body_length`、`fragment_offset` 和 `fragment_length`，所以一条握手消息可以拆到多个记录/数据报里。`dtls.zig` 提供：

- `buildHandshakeFragment` / `buildHandshakeFragments`：拆分握手体，保留同一个 `message_seq`；
- `HandshakeReassembler`：接受乱序、重叠、重复分片，按 `message_seq` 有序交付；不一致的参数（类型或总长不同）返回 `InvalidMessage`，超过内存上限返回 `TooLarge`/`ReassemblyFull`；
- `Flight`：虚拟时钟驱动的重传定时器，初始 1 s、每次翻倍、上限 60 s、默认 6 次。

`ch07/11_dtls_link` 在真实 UDP socket 上演示这条路径：ClientHello 被拆成 2 片，第一片发出后故意丢失第二片；接收端缓冲 1/2；定时器在 1000 ms 到期后重发两片（记录序号 1、2），重组得到 56 B 握手消息；随后 HelloVerifyRequest 与带 cookie 的 ClientHello#1 在同一 socket 上完成。实测输出：

```text
flight : ClientHello #0 body 44 B, 2 fragments of <= 22 B
frag   : server buffered 1/2 fragments, message complete: no
timer  : armed at 0 ms for 1000 ms, expired at 1000 ms: yes
timer  : retransmit #1, next timeout 2000 ms
frag   : server reassembled 3 datagrams -> 56 B handshake, sequence 0
cookie : ClientHello #1 72 B, echoed cookie 16 B, matches: yes
```

这两个基础课程只展示 DTLS 记录与握手骨架；证书、ServerKeyExchange、
CertificateVerify 在 2.10-2.12 补齐，DTLS-SRTP 导出见 2.7。它们仍是教学实现，
不能当作通用安全信道。

### 2.6 端到端 UDP 联调（`ch07/10_udp_link`）

前面的第 7 章课程都在内存里构造和解析报文。这一课把同样的字节送进真实的 loopback 数据报 socket，按候选对建立后的顺序走一遍：

1. 客户端发 STUN Binding Request（USERNAME + SOFTWARE + MESSAGE-INTEGRITY + FINGERPRINT，84 B）；
2. 服务端校验 HMAC 与指纹，用数据报的**源地址**生成 XOR-MAPPED-ADDRESS 并回复（84 B）；
3. 客户端验证回复，确认映射端口等于自己绑定的 UDP 端口；
4. 服务端发 RTP（PT=111，20 ms 时间戳步长 960），故意漏掉序号 3、把序号 5 延后，接收端统计丢包与重排；
5. 客户端按 RFC 3550 的 `lost/expected × 256` 生成 RTCP RR（32 B）回传，服务端解析出 fraction lost。

实测输出（默认 10 个 RTP 包）：

```text
STUN   : request  84 B -> server
STUN   : server   integrity=yes fingerprint=yes class=request attrs=4
STUN   : response 84 B -> client
STUN   : client   verified=yes observed=127.0.0.1:<port>
RTP    : server sent 9/10 packets (drop seq 3, delay seq 5)
RTP    : client received 9 datagrams (sent 9), expected 10, lost 1, reordered 1, fraction 25/256
RTCP   : client sent RR 32 B -> server
RTCP   : server   parsed RR: media ssrc=0x12345678 fraction=25/256 lost=1 highest=10
```

这一课补上了 `rtc/rtcp.zig` 的 **Receiver Report（PT 201）** 序列化；此前只有 SR。数据报辅助函数在 `common/net.zig`（`bindUdp`/`sendDatagram`/`sendDatagramTo`/`receiveDatagram`）。

**平台限制**：最初在 Zig 0.17.0 Windows 上观察到 Threaded 后端对
`Socket.receiveTimeout` 返回 `error.ConcurrencyUnavailable`，因此
`receiveDatagram` 采用阻塞语义；在 Windows 0.17.1 复测前继续保留。本课的收发
顺序严格一一对应，所以阻塞接收不会挂起。

### 2.7 SRTP 与 DTLS 密钥导出（`ch07/12_srtp`）

DTLS 完成握手后，媒体不再走 DTLS 记录，而是用导出的密钥保护 RTP。`rtc/srtp.zig` 实现 RFC 5764 与 RFC 3711 的默认保护套件 `SRTP_AES128_CM_HMAC_SHA1_80`（0x0001）：

| 步骤 | 规则 |
|------|------|
| 导出 | `PRF(master_secret, "EXTRACTOR-dtls_srtp", client_random ‖ server_random)`，长度 `2*(16+14) = 60 B` |
| 字段顺序 | client key(16) ‖ server key(16) ‖ client salt(14) ‖ server salt(14) |
| 会话密钥 | `PRF_n(k_master, x)`，其中 `x = master_salt XOR (label ‖ 0⁴⁸)`，label 0x00/0x01/0x02 分别对应加密/认证/salt |
| 加密 | AES-128-CM，只加密负载；`IV = (salt·2¹⁶) XOR (SSRC·2⁶⁴) XOR ((ROC·2¹⁶+SEQ)·2¹⁶)` |
| 认证 | `HMAC-SHA1(k_auth, 整个 SRTP 包 ‖ ROC)`，截断到 10 B |

验证方式：KDF 与 AES-CM 直接用 **RFC 3711 附录 B.3/B.2 的官方向量**（cipher key `C61E7A93…`、salt `30CBBC08…`、auth key `CEBE321F…`、keystream `E03EAD09…`），不依赖本工程自己的实现。

`ch07/12_srtp` 在真实 loopback UDP 上跑完整链条：X25519 → master secret → 60 B 导出 → 双向会话密钥 → 客户端 SRTP → 服务端解密 → 服务端回包 → 客户端解密 → 篡改拒绝。实测：

```text
dtls   : X25519 pre-master 32 B, master secret 48 B
keys   : client key  a9ccccdfb217de5e... salt c5ac839886c0...
keys   : server key  cc4a2d875a91c3ab... salt ff5787a5332d...
srtp   : client RTP 172 B -> SRTP 182 B (tag 10 B, header clear: yes)
srtp   : server decrypted 160 B payload, matches: yes
srtp   : server reply 45 B -> 55 B, client matches: yes
tamper : one payload bit flipped -> AuthenticationFailed
```

`ch07/12_srtp` 只展示固定 ROC=0 的基础路径；MKI、非零 KDR 和 AES-GCM 分别由
2.13 与 `ch07/18_srtp_mki`、`ch07/20_srtp_kdr`、`ch07/14_srtp_gcm` 覆盖，接收端
ROC 估算器见 2.8。

### 2.8 SRTCP、重放窗口与 ROC（`ch07/13_srtcp`）

控制包用与媒体不同的密钥：同一个 master key 的 label 0x03/0x04/0x05 分别导出 SRTCP 加密/认证/salt。SRTCP 的报文布局（RFC 3711 §3.4）：

```text
RTCP compound | E (1 bit) + SRTCP index (31 bits) | auth tag (10 B)
```

- 前 8 个八位组（第一个 RTCP 包的 V/P/RC/PT/length + SSRC）保持明文，从第 9 个八位组开始加密；
- IV 仍为 `(salt·2¹⁶) XOR (SSRC·2⁶⁴) XOR (index·2¹⁶)`，但这里的 `index` 是 31 位 SRTCP 索引；
- 标签覆盖整个包（含 E+index），不覆盖标签自身；`E=0` 时只认证不加密。

验证方式：`tools/srtcp_vectors.js` 用 Node 的 AES-CTR/HMAC **独立实现**同样的规则，生成 `src/rtc/srtcp_vectors.txt`；Zig 测试逐字节比对。实测：会话密钥 `4c1aa45a…` / `8d54534f…` / `9581c7ad…`，SR+SDES 44 B → SRTCP 58 B。

**重放窗口**：64 位滑窗，`bitmap` 的位 0 对应最高索引，位 d 对应 `highest-d`。重复包与超出窗口的旧包返回 `Replayed`。

**ROC 估计**（RFC 3711 附录 A）：接收端在 `{ROC-1, ROC, ROC+1}` 中选择使索引最接近当前状态的值，认证成功后再更新 `s_l`/`ROC`。实测：

```text
seq 65530 -> roc 0 index 65530
seq 65535 -> roc 0 index 65535
seq 2     -> roc 1 index 65538
late 65534 -> roc 0 index 65534, current roc 1 stays
```

`ch07/13_srtcp` 在真实 UDP 上收发同一个 SRTCP 包两次：第一次 `accepted`，第二次 `Replayed`；索引 1 的新包再次 `accepted`。

### 2.9 AES-GCM 保护套件（`ch07/14_srtp_gcm`）

RFC 7714 的 `AEAD_AES_128_GCM`（profile 0x0007）把加密与认证合成一步：16 B 密钥、12 B salt、16 B tag，没有独立的 HMAC 密钥。

| 项 | 规则 |
|----|------|
| DTLS 导出 | `2*(16+12) = 56 B`：client key、server key、client salt、server salt |
| KDF | RFC 3711 AES-CM PRF；SRTP 用 label 0x00/0x02，SRTCP 用 0x03/0x05；12 B salt 时 label 落在第 5 字节 |
| SRTP nonce | `salt XOR (00 00 ‖ SSRC ‖ ROC ‖ SEQ)` |
| SRTCP nonce | `salt XOR (00 00 ‖ SSRC ‖ 00 00 ‖ 0‖index)` |
| SRTP AAD | 整个 RTP 头（含 CSRC 与扩展） |
| SRTCP AAD | E=1：前 8 B + E/index；E=0：整个包 + E/index |
| 报文布局 | E=1：`header(8) ‖ cipher ‖ tag ‖ E‖index`；E=0：`packet ‖ tag ‖ E‖index` |

**官方向量对照**：RFC 7714 §16.1 的 SRTP（50 B → 66 B）、§17.1 的 SRTCP（52 B → 72 B，索引 0x5D4）与 §17.3 的 E=0 tagging（52 B → 72 B）均与 Zig 实现逐字节一致；翻转任意密文/头部位返回 `AuthenticationFailed`。KDF 的 12 B salt 分支用 `tools/srtcp_vectors.js` 的 Node 输出交叉验证。

`ch07/14_srtp_gcm` 在真实 UDP 上跑 SRTP + SRTCP + E=0 + 篡改拒绝，并对比开销：HMAC-SHA1 profile 的 tag 是 10 B，GCM 是 16 B。

**AES-256-GCM**（profile 0x0008）复用同一套 nonce/AAD 规则，但密钥 32 B、DTLS 导出 88 B，KDF 使用 RFC 6188 的 AES-256-CM PRF。已验证 RFC 7714 §16.2 的 SRTP（50 B → 66 B）、§17.2 的 SRTCP（52 B → 72 B）与 §17.4 的 E=0 tagging 均逐字节一致；256 位 KDF 用 Node 向量交叉验证。

MKI、AEAD MKI 布局与非零 key derivation rate 已在后续 2.13 与
`ch07/18_srtp_mki`、`ch07/20_srtp_kdr` 中实现。

### 2.10 DTLS 认证：ServerKeyExchange 签名（`ch07/15_dtls_auth`）

TLS 1.2 的 ECDHE_ECDSA 握手里，服务端在 Certificate 之后发 ServerKeyExchange，用证书私钥对 `client_random ‖ server_random ‖ params` 签名，客户端用证书公钥验证。`params` 布局（RFC 4492 §5.4）：

| 字段 | 长度 |
|------|------|
| curve_type（3 = named_curve） | 1 |
| named_curve（29 = x25519） | 2 |
| 公钥长度 + ECDHE 公钥 | 1 + N |
| hash 算法（4 = SHA-256） | 1 |
| 签名算法（3 = ECDSA） | 1 |
| 签名长度 + DER 签名 | 2 + M |

`dtls.zig` 提供 `buildSignedServerKeyExchange`、`parseServerKeyExchange`、`verifyServerKeyExchange`；签名用 Zig 的 `EcdsaP256Sha256`，按 TLS 要求 DER 编码。实测：SKE body **110 B**（params 36 + 算法 4 + DER 签名 70），正确签名返回 `yes`；换 client_random、改 ECDHE 公钥、换签名密钥三种篡改全部返回 `no`。

本节最初以调用方提供证书公钥为边界；证书链、信任库、有效期与扩展检查随后在
2.14 与 `ch07/19_dtls_chain` 中补齐。X.509 已支持 IPv4/IPv6 SAN、
dNS/URI/iPAddress `nameConstraints` 以及 basic OCSP 响应、CertID 匹配、状态和
签发者签名验证；间接 CRL 与 delta CRL 已补齐。仍未实现的是 OCSP 委托
responder/EKU/Nonce/HTTP 和 directoryName constraints。

### 2.11 X.509 证书与 Certificate 消息（`ch07/16_dtls_cert`）

`rtc/x509.zig` 提供最小的证书 DER 解析与生成（仅 P-256 / ECDSA-SHA256）：

- **解析**：Certificate → TBSCertificate → SubjectPublicKeyInfo，提取 `id-ecPublicKey` + `prime256v1` 公钥与 subject CN；支持短/长格式长度，拒绝不定长。
- **验证**：用提取的公钥验证 TBS 上的 ECDSA-SHA256 自签名。
- **生成**：v3 自签名证书，包含 version / serial / signature / issuer / validity / subject / SPKI。

`dtls.zig` 增加 Certificate 消息 framing：3 字节总长 + 每证书 3 字节长度 + DER。

实测：证书 **277 B**，Certificate body **283 B**；自签名验证 `yes`；用证书中提取的公钥验证 `ch07/15` 的 ServerKeyExchange → `yes`；换证书公钥或修改 TBS → `no`。生成的 DER 可直接被 OpenSSL 解析（`openssl x509 -inform DER -text` 显示 v3、`CN=rtc-zig`、`prime256v1`、`ecdsa-with-SHA256`）。

证书链与常用扩展在 2.14 中继续扩展；其他曲线、签名算法、
directoryName constraints 和 OCSP responder 委托授权仍未实现。

### 2.12 CertificateVerify（`ch07/17_dtls_verify`）

客户端发送证书后，用证书私钥对握手摘要签名（TLS 1.2 §7.4.8）：

- `transcript` = 到目前为止所有握手消息（包含 12 字节 DTLS 头）
- `digest` = SHA-256(transcript)
- `body` = hash 算法(1) ‖ 签名算法(1) ‖ 签名长度(2) ‖ DER 签名

`dtls.buildCertificateVerify` 用 `signPrehashed`（签名的是摘要，而不是原始消息），`verifyCertificateVerify` 用 `verifyPrehashed`。实测：ClientHello + ServerHello 共 104 B → body 74 B（算法 4/3，DER 签名 70 B）；正确 transcript/证书返回 `yes`，换 transcript 或换证书公钥返回 `no`；另一条 transcript 可独立签名并验证。

至此两侧认证链闭合：**X.509 证书 → ServerKeyExchange（服务端证明）→ CertificateVerify（客户端证明）**。

### 2.13 MKI 与主密钥轮换（`ch07/18_srtp_mki`）

RFC 3711 允许每个包携带 **Master Key Identifier（MKI）**，用来标识“这个包用哪把主密钥”派生出的会话密钥。换密钥（re-key）时，接收端同时保留新旧多把主密钥，靠 MKI 选密钥，不需要额外的信令往返。

**布局**（与 RFC 3711 图 1 / 图 2 一致）：

```
SRTP : [ RTP | MKI | auth tag ]
SRTCP: [ RTCP | E‖index | MKI | auth tag ]
```

**关键点：MKI 既不加密也不认证。** RFC 3711 §3.1 的原话是 “the MKI is not integrity protected as this does not provide any extra protection”。原因有两层：

1. **接收端必须先读 MKI 才能选密钥**，而校验 tag 需要先有密钥，所以 MKI 不可能在 tag 覆盖范围内；
2. 攻击者改 MKI 只能让接收端选错密钥 → 解密/校验失败丢包，**无法伪造数据**，因此不提供额外的安全性。

课程实测（`ch07/18_srtp_mki`，真实 UDP）：

- 两把主密钥 + 4 B MKI，密钥 A 发包 `36 B → 50 B`，轮换后用密钥 B 发包 `35 B → 49 B`，接收端按 MKI 命中对应上下文；
- 用密钥 A 解密钥 B 的包 → `MkiMismatch`；把密钥 A 的包贴上 MKI B → 同样 `MkiMismatch`（证明选密钥确实由 MKI 驱动，而不是“试出来的”）；
- 同一明文、同一密钥、只换 MKI → 最后 10 B tag 完全相同，直观说明 MKI 不在认证范围内；
- SRTCP 同布局：`8 B → 26 B`（+4 B index、+4 B MKI、+10 B tag），解密后索引与明文一致；
- AEAD 档的顺序 **不同**：`19 B → 39 B`（+16 B GCM tag、+4 B MKI），包尾 4 B 是 MKI 而不是 tag。

**布局总表**：

| Profile | SRTP | SRTCP |
|---------|------|-------|
| AES-CM | `[RTP \| MKI \| tag]` | `[RTCP \| E‖index \| MKI \| tag]` |
| AES-GCM | `[RTP \| ciphertext‖tag \| MKI]` | `[RTCP \| ciphertext‖tag \| E‖index \| MKI]` |

RFC 7714 §8.2 把 MKI 定义为 Raw Data，放在 **AEAD tag 之后**；RFC 3711 则把 MKI 放在 tag 之前。两种都能用，但**不能混**。

**实现边界**：

| 项目 | 状态 |
|------|------|
| AES-CM / HMAC-SHA1（0x0001、0x0002） | ✅ SRTP 与 SRTCP 均支持 MKI |
| AEAD_AES_128/256_GCM（0x0007、0x0008） | ✅ SRTP 与 SRTCP 均支持（`GcmContext.mki`、`protectRtcpGcmWithMki`） |
| 非零 key_derivation_rate | ✅ 见 §2.15 |

DTLS-SRTP（RFC 5764）本身不使用 MKI：双方各有一把导出密钥，轮换靠重新握手。因此 MKI 主要出现在 SDES/MIKEY 或长期多播场景。

> 注意：MKI 长度和位置必须在上下文生命周期内固定（RFC 3711 §3.2.1）。上面课程里接收端从包尾按“固定 4 B MKI + 固定 tag 长度”取字段，正是因为这条约束，而不是从包里自描述读取长度。

### 2.14 X.509 证书链验证（`ch07/19_dtls_chain`）

`ch07/16_dtls_cert` 只做了“自签名 + 指纹固定”，等价于 WebRTC 的 SDP fingerprint。真实 DTLS 部署会发一条链，验证方需要做这些独立检查：

| 检查 | 失败错误 | 说明 |
|------|----------|------|
| 有效期 | `NotYetValid` / `Expired` | 所有证书都必须在 `now` 的有效期内（含端点） |
| CA 标志 | `NotACertificateAuthority` | 叶之上的每个签发者必须有 `basicConstraints.cA = TRUE` |
| 密钥用途 | `KeyUsageViolation` | 签发者必须有 `keyCertSign`；叶若有 `keyUsage` 必须有 `digitalSignature` |
| 路径长度 | `PathLengthExceeded` | `pathLenConstraint` 限制其下可有多少个中间 CA |
| 名字链 | `NameMismatch` | 子证书的 issuer CN 必须等于父证书的 subject CN |
| 签名 | `BadSignature` | 用父证书公钥验证子证书 TBS 上的 ECDSA-SHA256 |
| 信任锚 | `UntrustedRoot` | 链顶必须与信任库中的根字节相同，或被某个根签发 |
| 吊销（CRL） | `Revoked` | 链中任一被该 CRL 签发的证书序列号在列表里 |
| CRL 时效 | `CrlExpired` | `now` 必须在 `thisUpdate..nextUpdate` 内 |
| CRL 签发者 | `CrlNameMismatch` | CRL 的 issuer 必须在链或信任库里能找到 |

`rtc/x509.zig` 的扩展：

- **解析**：issuer CN、serial、`Validity`（`UTCTime`/`GeneralizedTime` → Unix 秒）、`basicConstraints`（`cA` + `pathLenConstraint`）、`keyUsage` 位图与 `subjectAltName`；
- **验证**：`verifySignedBy`、`validateChain(chain, roots, now)`、`validateChainWithCrl(chain, roots, now, crl)`；
- **名字**：`matchesHost(host)` 支持 dNSName、单层通配 `*.example.com`、IPv4 和 IPv6 `iPAddress`；
- **名称约束**：`nameConstraints` 支持 permitted/excluded 的 dNSName、URI host、IPv4 和 IPv6 CIDR；
- **吊销**：`parseCrl` / `buildCrl`，ECDSA-SHA256 签名、序列号匹配、时效检查；
- **OCSP**：`parseOcspResponse` / `buildBasicOcspResponse`，CertID 的 SHA-1/SHA-256、good/revoked/unknown、`thisUpdate`/`nextUpdate`，用签发者公钥验证 `ResponseData` 签名；
- **生成**：`buildSignedP256` 可指定 issuer/subject、`is_ca`、`path_len`、`key_usage`、typed SAN、nameConstraints。

时间解析用 Howard Hinnant 的 `days_from_civil`，避免时区/闰年分支错误。

课程实测（`ch07/19_dtls_chain`，固定 `now = 2025-06-01`）：root 带 `CA:TRUE, pathlen:1` 与 `keyCertSign,cRLSign`，leaf 带 `digitalSignature` 与两个 dNSName；通配符 `a.example.com=yes`、`a.b.example.com=no`；Certificate 消息 body 约 680 B。反向用例逐一得到 `Expired`、`NameMismatch`、`NotACertificateAuthority`、`UntrustedRoot`、`BadSignature`、`PathLengthExceeded`、`KeyUsageViolation`；CRL 列出 leaf 序列号 → `Revoked`，未列出 → accepted，过期 CRL → `CrlExpired`。

独立复核：`--out chain` 写出的 DER 可被 OpenSSL 读取，

```sh
openssl x509 -inform DER -in chain-root.der -noout -ext basicConstraints,keyUsage
#   CA:TRUE, pathlen:1 / Certificate Sign, CRL Sign
openssl x509 -inform DER -in chain-leaf.der -noout -ext keyUsage,subjectAltName
#   Digital Signature / DNS:rtc-zig.test, DNS:*.example.com
openssl crl -inform DER -in chain-revoked.der -noout -text | head
#   Issuer: CN=rtc-zig root, Serial Number: 02, Revocation Date: ...
openssl verify -CAfile chain-root.pem -attime 1748736000 chain-leaf.pem  # OK
openssl verify -CAfile chain-root.pem -attime 1800000000 chain-leaf.pem  # expired
openssl ocsp -respin chain-ocsp-good.der -issuer chain-root.pem -cert chain-leaf.pem -VAfile chain-root.pem -no_nonce
#   Response verify OK; Cert Status: good
openssl ocsp -respin chain-ocsp-revoked.der -issuer chain-root.pem -cert chain-leaf.pem -VAfile chain-root.pem -no_nonce
#   Response verify OK; Cert Status: revoked, Revocation Time: May 20 00:00:00 2025 GMT
```

与课程在同一时刻的结论一致。

间接 CRL 与 delta CRL 由 `ch07/31_crl_indirect` 演示：root 为 intermediate
签发的叶证书发布 indirect base CRL（`CRLNumber=1`、`indirectCRL=TRUE`、
入口带 `CertificateIssuer` 与 `reasonCode`），再发布 delta CRL
（`BaseCRLNumber=1`、`CRLNumber=2`），用 `removeFromCRL` 释放旧入口并撤销第二张
叶证书。合并规则实现 RFC 5280 §5.2.4 的签发者、作用域与编号检查；OpenSSL
能读取两份 CRL，显示 `Indirect CRL`、`Delta CRL Indicator`、`Certificate Issuer`
与 `Remove From CRL`，且两份签名均为 `verify OK`。

**实现边界**：名字链按 CN 比较（不是完整 DER Name）；SAN 与 nameConstraints
支持 DNS、IPv4/IPv6 和 URI host，但不支持 directoryName constraints；OCSP 只支持
直接由签发者签名的 basic response，不处理委托 responder EKU、响应内证书链、
RFC 9654 Nonce 或 HTTP 传输；CRL 支持直接/间接与 delta，但不处理分发点 URL、
原因标志全集或外部 CRL 合并；中间 CA 可以任意层级，但每层都必须是
P-256/ECDSA-SHA256。

### 2.15 非零 key_derivation_rate（`ch07/20_srtp_kdr`）

`kdr = 0` 时会话密钥只派生一次；非零时派生输入变为：

```
r      = index DIV kdr        （a DIV 0 = 0）
key_id = <label> || r          （与 master_salt 右对齐）
x      = key_id XOR master_salt
key    = AES-CM(k_master, x * 2^16)
```

IV 仍用完整 `index`，所以换密钥不会改变 keystream 位置。RFC 3711 限定 `kdr ∈ {1,2,4,...,2^24}`，`isValidKdr` 会拒绝非 2 的幂（除法公式本身对任意值成立）。

`KeySchedule` / `SrtcpKeySchedule` 缓存**当前与上一个** interval：乱序包跨过边界时不会重复派生；第三个 interval 到来才淘汰最早的一个。调用方把 `keysFor(index).keys` 放进 `Context`，与 `IndexEstimator` 配合就能做到“先定 index、再取密钥、再验 tag”。

课程实测（`kdr = 256`）：索引 0/255 同密钥，256/511 同密钥，512 再换；一个 1000 包的序列只需 4 次派生；索引 512 回退命中缓存；跨边界用旧密钥解新包得到 `AuthenticationFailed`；SRTCP 与 AES-GCM 同样随 `r` 轮换。

**独立校验**：RFC 3711 附录 B.3 只有 `kdr = 0`，所以非零档没有官方向量。`tools/srtp_kdr_vectors.js` 用 Node 的 AES-CTR 独立实现 §4.3.1，生成 `src/rtc/srtp_kdr_vectors.txt`（kdr 0/256/65536 × 7 个 index × 6 个 label + GCM 组）。测试逐行比对，并因为 kdr=0 行复现了 RFC 数值，脚本本身也有了锚点。

## 3. 第 8 章 传输控制优化

### 3.1 拥塞控制

- **基于延迟**：排队延迟上升 → 降速；下降 → 试探升速。
- **基于丢包**：丢包率高 → 降速。
- **GCC**：延迟 + 丢包混合，WebRTC 常用。
- **BBR**：基于瓶颈带宽与 RTT 的模型。

实现要点：

- 发送端 pacer：按目标码率平滑发送；
- 接收端反馈：RR、TWCC；
- 带宽估计的平滑与迟滞；
- 与编码器码率控制联动。

**Zig 实现**：`rtc/congestion.zig` 用「窗口内累积时延 / 媒体时间」估算排队斜率（阈值 12.5 ms/s，再做 EWMA），叠加上 200 包滑动窗口的丢包率，驱动 AIMD（过载/丢包 >10% 乘 0.85，正常且丢包 <2% 乘 1.05）。`observationsFromTwcc` 直接消费 `rtcp_fb.Twcc` 的状态与增量，把第 7 章的反馈接到估计器上。`rtc/pacer.zig` 是漏桶 + 5 ms 突发信用。

`ch08/01_congestion` 实测（2 Mbit/s → 1 Mbit/s @8 s）：延迟+丢包控制器最大队列 **189.6 ms**、丢包 **0.4%**；只看丢包的控制器最大队列 **387.6 ms**、丢包 **7.2%**。差异来自延迟信号在队列刚涨到 33 ms 时就给出 78.7 ms/s 的正斜率，先于丢包触发降速。

### 3.2 弱网降级

- 识别：RTT、丢包、抖动、队列延迟；
- 分级：降分辨率/帧率/码率、关视频、切音频、降级编码；
- 避免抖动：迟滞与最短保持时间。

弱网分级未单独成模块：它消费 `congestion.zig` 的信号，由应用层映射到编码器参数；第 9 章的流水线会提供挂点。

### 3.3 抖动缓存与平滑发送

- **抖动缓存**：按 RTP 时间戳重排、等待、丢帧；
- **NetEQ**：自适应缓冲、丢包隐藏、加速/减速播放；
- **Pacer**：把编码帧按时间切片发送，避免突发。

**Zig 实现**：`rtc/jitter_buffer.zig` 用「最小到达偏移 + 帧间隔」生成播放调度表，区分迟到帧、重复帧与播放空洞；迟到会抬高目标延迟，连续 200 帧干净后再逐步降低。`ch08/02_jitter_buffer`（300 帧、丢 5%、抖动 0-44 ms）实测：固定 20 ms 投递 228 帧、迟到 146、空洞 91、平均延迟 40.0 ms；自适应收敛到 45 ms，投递 284 帧、迟到 3、空洞 34、平均延迟 59.2 ms。

### 3.4 错误恢复

- **NACK/RTX**：重传丢失包；
- **FEC**：前向纠错，牺牲带宽换低延迟；
- **PLC**：丢包隐藏（音频）；
- **关键帧请求**：PLI/FIR。

**Zig 实现**：`rtc/recovery.zig` 提供有界 NACK 缓存与 4+1 XOR FEC。`ch08/03_recovery` 实测：均匀 5% 丢包时 FEC 残留 **0.2%**（开销 25%）；突发 5 连丢时 FEC 残留 **4.0%**，而 NACK 全部恢复，代价是 50 ms 与 5% 反向流量。关键帧请求已在 `rtcp_fb.zig` 的 PLI/FIR 中实现。

## 4. 第 9 章 可扩展架构

### 4.1 应用形态

- 1:1 通话；
- 多人会议/在线教育；
- 游戏语音/VR；
- 直播连麦。

### 4.2 媒体服务器

| 架构 | 特点 |
|------|------|
| Mesh | 端到端，适合小规模 |
| MCU | 服务器混流，CPU 高，带宽低 |
| SFU | 服务器转发，扩展性好，WebRTC 主流 |
| 级联 | 多 SFU 互联，跨区域 |

### 4.3 流水线

```text
采集 → 前处理 → 编码 → 打包 → 发送
接收 → 解包 → 抖动缓存 → 解码 → 后处理 → 渲染
```

每个节点：

- 输入/输出格式；
- 线程模型；
- 背压与丢帧；
- 指标埋点。

**Zig 实现**：`rtc/pipeline.zig` 提供同步有界通道（`block` / `drop_oldest` / `drop_newest`）。`ch09/01_pipeline`（60 fps 生产、20 fps 消费、4 槽）实测：`block` 接受 244/721、无丢包、延迟 p50/p95 190/200 ms；`drop_oldest` 接受 721、丢 477、延迟 60/65 ms；`drop_newest` 延迟与 `block` 相同但丢了 477 帧，说明保留旧帧会牺牲新鲜度。`ch09/02_topology` 对比 1.5 Mbit/s 流在 Mesh/SFU/MCU 下的客户端上行与服务器开销：8 人时 mesh 每客户端 10.5 Mbit/s、SFU 服务器 84 Mbit/s、MCU 24 Mbit/s + 16 个编解码单元。

### 4.5 真实多节点回环（`ch09/03_loopback`）

上一节的拓扑数字是公式。这一节在本机用 **真实 UDP socket** 搭出三个客户端和一个 SFU 式中继：

```text
c0 --\
c1 ---> relay ---> 除发送者以外的每个客户端
c2 --/
```

每个 round：三个客户端各发一个 RTP 包给中继 → 中继收满 3 个包、各转发给另外两人 → 每个客户端收满 2 个包。SSRC 标识发送者，sequence 每 round +1，因此接收端能同时统计**延迟**（本地单调时钟）与**丢包**（序号空洞）。中继在中间 round 故意丢弃 `c0 → c1` 的一次转发，用来验证丢失统计不是“永远为 0”。

为什么用同步调度而不是超时：Zig 0.17 的 Windows 后端没有可移植的定时接收（见 `doc/zig/0.17-notes.md` 第 15 节），而这里每个 socket 在每一 round 的应收数量是确定的，所以阻塞接收不会死锁。这也意味着它是**可重复的测试**，不是压力测试。

实测（20 round，160 B payload，RTP 172 B）：

- 中继入口 60 包 / 10,320 B，出口 119 包 / 20,468 B；
- 每个客户端 40 个应收包；`c1 <- c0` 因故意丢弃只有 19 个，`lost=1`，其余 20/20、`bad=0`；
- 单跳回环延迟约 0.13–1.0 ms（min/avg/p95/max 逐对打印）；
- 扇出 = 出口/入口 = 2.00x（119 + 1 丢弃 = 120 / 60），与 N-1 一致。

`--rounds 200 --payload 400` 同样通过：600 入口包、1199 出口包、丢失仍为 1，说明计数与延迟统计不随轮数漂移。

**边界**：全部在 127.0.0.1、单进程、无真实网络抖动/带宽限制；中继是应用层转发，不是完整 SFU（无 SSRC 重写、无拥塞控制、无选择性转发）。真实弱网行为仍由第 8 章的模拟链路覆盖。

### 4.4 高可用与全球化

- 就近接入、边缘转发、回源；
- 负载均衡、健康检查、故障转移；
- 区域亲和与合规；
- 监控与容量规划。

## 5. 第 10 章 评价指标

### 5.1 总体指标

| 类别 | 指标 |
|------|------|
| 成功 | 加入成功率、首帧成功率、建连时延 |
| 延迟 | 端到端延迟、按键到显示、网络 RTT |
| 卡顿 | 卡顿率、卡顿时长、卡顿次数 |
| 质量 | 分辨率、帧率、码率、丢帧率 |

### 5.2 视频质量

- 客观：PSNR、SSIM、VMAF（需要参考视频/模型）。
- 主观：MOS、成对比较、专家评分。
- 实时场景更关注“卡顿/延迟”，而不是单帧 PSNR。

**本项目分工**：PSNR 与 SSIM 自己实现（`rtc/metrics.zig`，`ch10/02_quality`）；VMAF 不实现，由 `ch10/03_quality_tools` 输出 Y4M，再用 ffmpeg 的 `libvmaf` 打分。本机实测（640×360、30 帧合成素材）：降质对 **67.73**，同一素材自比 **99.91**（整数特征导致不是精确 100），ffmpeg PSNR `y:22.960738` 与本课的序列 PSNR 22.96 dB 一致。完整命令与门禁见 [`quality-external.md`](quality-external.md)。

### 5.3 音频质量

- 客观：PESQ、POLQA、ViSQOL（需要工具/模型）。
- 主观：MOS。
- 工程指标：丢包率、抖动、underrum、AEC 残留。

**本项目分工**：PESQ 不实现，`ch10/03_quality_tools` 输出 16 kHz 单声道 WAV，用 `pesq` 包打分；POLQA 是商业许可、无公开参考实现，只登记为“持证工具验收”。合成扫频素材上 PESQ wb 得到 1.01（地板值，只证明工具链可用，不代表音质）；真实录音才有意义。详见 [`quality-external.md`](quality-external.md)。

### 5.4 网络与稳定性

- 弱网模拟：丢包、延迟、抖动、带宽限制、乱序。
- 工具：`tc netem`（Linux）、Clumsy（Windows）、网络模拟器。
- 稳定性：长时间运行、内存增长、句柄泄漏、崩溃率。

**Zig 实现**：`rtc/metrics.zig` 的 `Histogram` 用最近秩法算分位，`SessionReport` 把原始计数换算为成功率/卡顿率/投递率/码率；`psnr` 与 8×8 分块的 `ssim` 作用于 8-bit 灰度平面。`ch10/01_metrics` 给出好/差会话对比（成功率 98% vs 85%，卡顿 2.0% vs 20.0%，投递 99.4% vs 83.3%）；`ch10/02_quality` 在 64×64 图上给出噪声 ±5 → 38.19 dB / 0.9605、平移 1 px → 10.38 dB / 0.2788。PSNR/SSIM 由 `tools/quality_vectors.py` 独立实现校验。注意：这里的 SSIM 是 8×8 均匀块，不是 ffmpeg 的 11×11 高斯，跨工具数值不可直接比较；VMAF/PESQ 不在 Zig 内重实现，由 `ch10/03_quality_tools` 输出素材交给外部工具验收。

## 6. Zig 实现优先级

| 优先级 | 模块 | 理由 |
|--------|------|------|
| P0 | `codec/deflate` | 标准库已有，容易验证 |
| P0 | `rtc/rtp`、`rtc/rtcp` | 包结构清晰，测试容易 |
| P0 | `rtc/sdp` | 纯文本，适合做解析器 |
| P1 | `rtc/stun`、`rtc/ice`（最小） | 本机回环可验证 |
| P1 | `rtc/jitter_buffer`、`rtc/pacer` | 可用离散事件模拟 |
| P1 | `file/mp4`（解析） | 与第 6 章衔接 |
| P2 | H.264/Opus 解码 | 需要 C 库，后置 |
| P2 | 拥塞控制 | 需要可靠模拟环境 |

## 7. 安全与合规提醒

- DTLS/SRTP 是媒体加密的基础；不要把“明文 RTP”用于公网。
- 信令必须鉴权；房间/用户 ID 不能只靠客户端声明。
- 录屏/录音/摄像头采集涉及隐私与当地法规；示例中要明确权限与数据处理方式。
- 第三方编解码库（FFmpeg/OpenH264/Opus）有各自的许可证，引入前确认与 MIT 的兼容性。

## 8. 练习与验收（第 6-10 章）

以下练习是本移植的延伸题，不是书籍原文；每题都给出可执行的验收方式。

### 8.1 第 6 章 编解码与容器

1. 给 `file/jpeg.zig` 加灰度（单分量）解码：用 `ffmpeg -pix_fmt gray` 生成样本，逐像素与 ffmpeg 输出比对。
2. 用带 restart marker 的 4:2:0 JPEG 验证 RSTn 边界；故意删掉一个 RST 标记，确认解码器报错而不是输出错位图像。
3. 给 `file/mp4.zig` 加 `moof`/`traf` 解析，读出分片 MP4 的样本；说明 `co64` 与大文件偏移的关系。
4. 在 `codec/deflate.zig` 之上实现 ZIP 中央目录读取，并用 `unzip -l`/`unzip -p` 交叉验证。
5. 比较 zlib 与 gzip 容器的头部差异，解释为什么同一段数据只差 2 字节。

### 8.2 第 7 章 信令与传输

1. 给 `stun.zig` 实现 MESSAGE-INTEGRITY-SHA256（RFC 8489），与现有 SHA1 版本共存，并用独立向量验证。
2. 给 `turn.zig` 的模拟服务端加 Permission 过期与 Refresh lifetime 上限，验证过期后 Allocate/ChannelData 的行为。
3. 给 `ice.zig` 加角色冲突处理：双方都声明 controlling 时按 tiebreaker 决定，补一个双向检查的单元测试。
4. ✅ 已实现 `srtp.ReplayWindow`（64 包）与 `srtp.IndexEstimator`（ROC 自动更新）；验证见 `ch07/13_srtcp`。可继续做：把窗口做成可配置大小时验证 >64 的乱序。
5. 实现 RFC 8888 的 CCFB（FMT=11），对同一段 60 包轨迹比较它与 TWCC 的到达时间报告。
6. SCTP：I-DATA（RFC 8260）未做；流复位/add-streams 已实现（`ch07/30_sctp_reconfig`），AUTH 与 PMTU 见 `ch07/28`、`ch07/29`。
7. ✅ 已实现 SRTCP（E 标志、31 位索引、10 B tag）与 label 0x03/0x04/0x05；验证见 `ch07/13_srtcp`。
8. ✅ AES-256-GCM 与两种档的 MKI 已实现（`ch07/14_srtp_gcm`、`ch07/18_srtp_mki`），非零 KDR 也已完成（`ch07/20_srtp_kdr`）。可继续做：把 `KeySchedule` 接入 `Context`，让 `protect` 自动按 index 取密钥；再给 AEAD 档缓存派生结果。
9. ✅ 已实现证书链验证、IPv4/IPv6 SAN、dNS/URI/iPAddress nameConstraints、basic OCSP、间接 CRL 与 delta CRL，见 `ch07/19_dtls_chain`、`ch07/31_crl_indirect`。可继续做：OCSP 委托 responder/EKU/Nonce/HTTP。

### 8.3 第 8-10 章 传输控制与架构

1. 用真正的趋势线滤波替换 `congestion.DelayEstimator` 的窗口斜率，在同一模拟链路上比较目标码率曲线。
2. 给带宽估计加启动（乘性增长）与排空（drain）状态，验证从 800 kbit/s 到瓶颈的收敛时间。
3. 让 FEC 自适应：按滑动丢包率选择 4+1/8+1/不启用，在均匀与突发两种轨迹上比较开销与残留。
4. 给 NACK 加播放截止时间，统计“虽恢复但已过期”的帧数，说明重传与抖动缓存的耦合。
5. 在 `pipeline.Channel` 上实现扇出：一个慢订阅者不应拖慢其他订阅者，用延迟分位验证。
6. 用 `metrics.Histogram` 实现卡顿检测（相邻帧间隔超过阈值），在合成轨迹上验证次数与时长。
7. 只对 Y 平面计算 PSNR，与 RGB 全通道 PSNR 对比，解释差异来源。
8. 给 `ch09/03_loopback` 加第二个中继跳（c0 → relay1 → relay2 → c1），用接收端序号空洞验证多跳丢包累计；再给中继加固定时延注入，比较单跳与双跳的 p95。
9. 把 `ch10/03_quality_tools` 的输出接入 CI：用 `libvmaf` 的 JSON 取 `pooled_metrics.vmaf.mean`，对固定素材做 ±1.5 回归门禁；再用一个真实 16 kHz 语音样本跑 PESQ，记录工具版本与 MOS-LQO。

验收原则：新增行为必须有单元测试；能用外部工具（ffmpeg、Python、Node、`unzip`）复核的，必须给出命令；课程输出仍保持纯 ASCII。
