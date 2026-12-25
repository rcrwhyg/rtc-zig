# SCTP 与 WebRTC DataChannel RFC

> 元数据核对：2026-12-25。本文记录项目映射，不替代 RFC 原文。

## SCTP 基础与 DTLS 封装

| 文档 | 状态与角色 | 当前实现 | 缺口 / 下一步 |
|------|------------|----------|---------------|
| [RFC 4960](https://www.rfc-editor.org/rfc/rfc4960) | 项目基线；已被 RFC 9260 替代 | 公共头、CRC-32c、INIT/SACK/DATA、分片重组、拥塞/RTO/快速重传/超时、路径集合与 PMTU 探针；`src/rtc/sctp*.zig` | 课程子集；I-DATA、完整认证密钥管理与部分路径状态未做 |
| [RFC 9260](https://www.rfc-editor.org/rfc/rfc9260) | 现行 SCTPbis | 计划 | 建立与 4960 的差异矩阵后再迁移，保持现有课程向量 |
| [RFC 8261](https://www.rfc-editor.org/rfc/rfc8261) | 现行 SCTP over DTLS，已由 RFC 8899/8996 更新 | WebRTC 端口约定与 DTLS 上封装语义由课程/SCTP 模块体现 | 未实现完整关联复用与真实 DTLS-SCTP 组合运行时 |
| [RFC 8899](https://www.rfc-editor.org/rfc/rfc8899) | 现行 DPLPMTUD；更新 RFC 4960/8261 | `src/rtc/sctp_runtime.zig` 的二分探针，属于简化实现 | 无 ICMP、无完整 PLPMTUD 状态机；不宣称一致实现 |

## DataChannel

| 文档 | 状态与角色 | 当前实现 | 缺口 / 下一步 |
|------|------------|----------|---------------|
| [RFC 8831](https://www.rfc-editor.org/rfc/rfc8831) | 现行 WebRTC Data Channels 框架 | 项目中通过 SCTP + DCEP + DTLS 课程组合体现 | 未实现浏览器信令/传输状态机 |
| [RFC 8832](https://www.rfc-editor.org/rfc/rfc8832) | 现行 DCEP | DATA 上 PPID 50 的 OPEN/ACK 编解码；`src/rtc/sctp.zig`、`ch07/09_sctp` | 完整关闭与重传场景仍由关联状态机承担 |

## SCTP 扩展

| 文档 | 状态与角色 | 当前实现 | 缺口 / 下一步 |
|------|------------|----------|---------------|
| [RFC 3758](https://www.rfc-editor.org/rfc/rfc3758) | 现行部分可靠扩展 | FORWARD-TSN 编解码与按 `(stream, SSN)` 丢弃；`ch07/23_sctp_runtime` | 只实现课程所需部分可靠流程 |
| [RFC 8260](https://www.rfc-editor.org/rfc/rfc8260) | 现行用户消息交错调度 | 计划 | I-DATA chunk、调度器与跨流交错测试 |
| [RFC 4895](https://www.rfc-editor.org/rfc/rfc4895) | 现行 AUTH chunk | SHA-1/SHA-256、整包 HMAC、Keyring、轮换；`ch07/28_sctp_auth` | HMAC ID 0 密钥管理 chunk 未做，当前使用预共享密钥 |
| [RFC 6525](https://www.rfc-editor.org/rfc/rfc6525) | 现行流重配置 | Add Outgoing/Incoming Streams、Outgoing SSN Reset、响应与流上限增长；`ch07/30_sctp_reconfig` | Incoming SSN Reset 运行时路径未完成；TSN 重置边界需继续补齐 |

## 项目边界

- SCTP 运行时是发送端/协议状态实验实现，不是完整操作系统 SCTP 栈。
- AUTH 已验证“改 payload 后重算 CRC 仍因 HMAC 失败”，不得把 CRC 当作认证。
- RFC 8260 与完整 RFC 8899 是后续任务，不应在现状文档中标记为已完成。
