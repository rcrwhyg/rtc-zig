# RTC 信令、NAT 与实时传输 RFC

> 元数据核对：2026-12-25。本文记录项目映射，不替代 RFC 原文。

## SDP 与 Offer/Answer

| 文档 | 状态与角色 | 当前实现 | 缺口 / 下一步 |
|------|------------|----------|---------------|
| [RFC 4566](https://www.rfc-editor.org/rfc/rfc4566) | 项目基线；已被 RFC 8866 替代 | `src/rtc/sdp.zig` 解析/序列化 `v/o/s/c/t/m/a`、`rtpmap`/`fmtp`、session/media 属性 | 保持兼容；后续评估 RFC 8866 差异 |
| [RFC 8866](https://www.rfc-editor.org/rfc/rfc8866) | 现行 SDP | 计划 | 建立语法差异测试后再迁移，不静默替换 |
| [RFC 3264](https://www.rfc-editor.org/rfc/rfc3264) | 现行 Offer/Answer 模型，已由多个 RFC 更新 | `src/rtc/sdp.zig` 的交集与答案生成；`ch07/02_sdp` | 目前是媒体行/编解码协商子集，不是完整 O/A 状态机 |

## RTP / RTCP 与反馈

| 文档 | 状态与角色 | 当前实现 | 缺口 / 下一步 |
|------|------------|----------|---------------|
| [RFC 3550](https://www.rfc-editor.org/rfc/rfc3550) | 现行 Internet Standard；有多个 update | RTP 固定头/CSRC/扩展、padding、RTCP SR/RR/SDES/BYE；`ch07/04_rtp_rtcp`、`ch07/10_udp_link` | 仅实现课程所需子集；完整反馈/报告状态机未做 |
| [RFC 3551](https://www.rfc-editor.org/rfc/rfc3551) | 现行 AVP profile | `src/rtc/sdp.zig` 的常见静态 payload type 回退 | 静态表为常用子集 |
| [RFC 4571](https://www.rfc-editor.org/rfc/rfc4571) | 现行 | `src/common/net.zig` 的 16 位大端长度前缀；`ch07/25_ice_tcp` | ICE-TCP 已验证；TURN 控制连接使用 STUN 自身长度，不使用本封装 |
| [RFC 4585](https://www.rfc-editor.org/rfc/rfc4585) | 现行 RTP/AVPF | Generic NACK、PLI；`ch07/05_rtcp_feedback` | 只覆盖常用反馈子集 |
| [RFC 5104](https://www.rfc-editor.org/rfc/rfc5104) | 现行 AVPF codec control | FIR；`ch07/05_rtcp_feedback` | 其他 CCM 未实现 |
| [RFC 8888](https://www.rfc-editor.org/rfc/rfc8888) | 现行 CCFB（RTPFB FMT=11） | 计划 | 作为 TWCC 草案之外的标准轨拥塞反馈方案 |
| `draft-holmer-rmcat-transport-wide-cc-extensions-01` | 项目使用的草案 | TWCC 游程块与状态向量块；`src/rtc/rtcp_fb.zig` | 不是 RFC；保留 WebRTC 兼容，增加 RFC 8888 对照 |
| `draft-alvestrand-rmcat-remb-03` | 项目使用的草案 | REMB 指数/尾数码率编码；`src/rtc/rtcp_fb.zig` | 不是 RFC；课程要求兼容，未见完全等价标准轨替代 |

## STUN、ICE 与 TURN

| 文档 | 状态与角色 | 当前实现 | 缺口 / 下一步 |
|------|------------|----------|---------------|
| [RFC 5389](https://www.rfc-editor.org/rfc/rfc5389) | 项目基线；已被 RFC 8489 替代 | STUN 头/属性、XOR-MAPPED-ADDRESS、SHA-1 MESSAGE-INTEGRITY、FINGERPRINT、长期密钥；`src/rtc/stun.zig` | 保留现有向量；RFC 8489 的 SHA-256 与属性差异未迁移 |
| [RFC 8489](https://www.rfc-editor.org/rfc/rfc8489) | 现行 STUNbis | 计划 | 增加 MESSAGE-INTEGRITY-SHA256 独立实现与向量测试 |
| [RFC 8445](https://www.rfc-editor.org/rfc/rfc8445) | 现行 ICE，替代 RFC 5245 | 候选、foundation、配对/剪枝、状态机、角色冲突、restart；`src/rtc/ice.zig` | TURN 候选自动收集与常驻事件循环未做，课程由脚本驱动 |
| [RFC 7675](https://www.rfc-editor.org/rfc/rfc7675) | 现行 ICE consent freshness | `src/rtc/ice.zig` 的 `Consent`；`ch07/21_ice_udp` | 未实现完整调度器，由调用方推进时间 |
| [RFC 6544](https://www.rfc-editor.org/rfc/rfc6544) | 现行 ICE-TCP | active/passive/so 配对、TCP 候选优先级、真实 loopback；`ch07/25_ice_tcp` | 仅验证主动侧检查与被动监听子集 |
| [RFC 5766](https://www.rfc-editor.org/rfc/rfc5766) | 项目基线；已被 RFC 8656 替代 | UDP 中继、认证/配额、EVEN-PORT、ChannelData；成功 Allocate 与新事务 437；40 秒/1024 条通用事务缓存；最小 TLS 1.2 控制连接适配；`src/rtc/turn*.zig`、`src/rtc/tls_server.zig` | TLS 1.3、会话恢复、重协商、ALPN、客户端证书与完整 TURNbis 属性未做 |
| [RFC 8656](https://www.rfc-editor.org/rfc/rfc8656) | 现行 TURNbis | 已吸收 RFC 7983/8656 的 channel 范围 `0x4000..0x4FFF` 与重复 Allocate 437/重传语义 | `ADDITIONAL-ADDRESS-FAMILY`、`ADDRESS-ERROR-CODE`、TLS 和完整 TURNbis 迁移仍计划 |
| [RFC 6062](https://www.rfc-editor.org/rfc/rfc6062) | 现行 TURN TCP allocations | TCP Allocate、Connect、ConnectionBind、双向字节；出站 Connect 与入站 peer 均有真实 loopback 课程；Connect pending/完成响应可重放；`ch07/27_turn_tcp`、`ch07/32_turn_incoming` | 完整客户端超时重传状态机未做 |

## 项目边界

- TURN 成功 Allocate 保存创建事务 ID 与原始响应字节；所有已认证请求另有 40 秒、
  1024 条上限的通用事务缓存，键为 5-tuple、transaction ID、method 与请求指纹。
  相同事务重传精确重放，重复 Connect pending 不会创建第二条连接，不同 Allocate
  事务返回 437。
- ICE 模块返回动作/状态，不隐藏 socket 或全局事件循环；真实 socket 课程负责
  驱动。
- TWCC 与 REMB 是部署草案兼容，不应在对外说明中写成 IETF RFC。
