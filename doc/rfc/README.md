# RFC 与协议基线索引

> 元数据核对日期：2026-12-25。来源：RFC Editor 官方
> `rfc-editor.org/rfc/rfcNNNN.json`。

机器可读基线在 [`status.json`](status.json)；每个基线 RFC、当前替代 RFC 和现行
标准集合都由 [`tools/check_rfc_status.py`](../../tools/check_rfc_status.py) 检查。

本项目是教学型实现，代码当前支持的部分协议基于较早期 RFC。若基线 RFC 已被
替代，本文同时记录“项目基线”和“现行标准”，避免把兼容实现误解为最新协议。

## 标记

| 标记 | 含义 |
|------|------|
| **基线** | 代码的线格式、字段或状态机主要以该文为准 |
| **现行** | RFC Editor 当前未标记为 obsolete 的文档 |
| **计划** | 已登记方向，但当前未实现或未完成迁移 |
| **草案** | 尚无 RFC 状态，代码固定实现某个 WebRTC 部署草案 |
| **部分** | 只实现与课程相关的子集，不代表完整一致性 |

本目录只固化项目映射、实现边界和迁移决策，不复制 RFC 全文。字段、错误码、
状态转换或字节布局不确定时，应打开表中官方链接核对原文。

## 文档导航

| 文件 | 范围 |
|------|------|
| [`rtc-transport.md`](rtc-transport.md) | SDP、RTP/RTCP、反馈、STUN、ICE、TURN |
| [`media-security.md`](media-security.md) | DTLS、TLS 套件、X.509、SRTP/SRTCP |
| [`sctp.md`](sctp.md) | SCTP、DTLS 封装、DataChannel、AUTH、重配置与 PMTU |

跨协议基础：

| RFC | 状态 | 项目用途 | 实现 |
|-----|------|----------|------|
| [RFC 3629](https://www.rfc-editor.org/rfc/rfc3629) | 现行 Internet Standard | 严格 UTF-8 校验 | `src/common/utf8.zig` |
| [RFC 3264](https://www.rfc-editor.org/rfc/rfc3264) | 现行 Proposed Standard，已更新 | SDP Offer/Answer 模型 | 部分：Offer/Answer 交集与答案生成 |
| [RFC 8866](https://www.rfc-editor.org/rfc/rfc8866) | 现行，替代 RFC 4566 | 当前 SDP 标准 | 尚未迁移；代码基线仍为 RFC 4566 |

## 基线到现行标准

以下是当前实现中最容易误判的状态。迁移必须独立设计，不能在普通修复中静默改变
线格式：

| 项目当前基线 | RFC Editor 状态 | 本项目决策 |
|--------------|-----------------|------------|
| [RFC 4566](https://www.rfc-editor.org/rfc/rfc4566) SDP | 已被 [RFC 8866](https://www.rfc-editor.org/rfc/rfc8866) 替代 | 保持当前解析与课程行为；SDPbis 列为后续兼容迁移 |
| [RFC 4492](https://www.rfc-editor.org/rfc/rfc4492) ECC TLS 套件 | 已被 RFC 8422 替代，RFC 8422 又已被 RFC 9846 替代 | 保持 DTLS 1.2 课程基线；TLS 1.3/DTLS 1.3 另立任务 |
| [RFC 5389](https://www.rfc-editor.org/rfc/rfc5389) STUN | 已被 [RFC 8489](https://www.rfc-editor.org/rfc/rfc8489) 替代 | 保留 SHA-1 long-term 与现有课程；SHA-256 迁移列为计划 |
| [RFC 5766](https://www.rfc-editor.org/rfc/rfc5766) TURN | 已被 [RFC 8656](https://www.rfc-editor.org/rfc/rfc8656) 替代 | 保留现有 UDP/TCP allocation 语义；TURNbis 与 TLS 迁移单独规划 |
| [RFC 4960](https://www.rfc-editor.org/rfc/rfc4960) SCTP | 已被 [RFC 9260](https://www.rfc-editor.org/rfc/rfc9260) 替代 | 保持当前课程与向量；SCTPbis 迁移列为后续任务 |
| [RFC 6347](https://www.rfc-editor.org/rfc/rfc6347) DTLS 1.2 | 已被 [RFC 9147](https://www.rfc-editor.org/rfc/rfc9147) 替代 | 当前明确实现 DTLS 1.2 子集；DTLS 1.3 为独立阶段 |

## 草案依赖

当前代码中有两个 WebRTC 部署草案，不应描述为正式 RFC：

| 草案 | 用途 | 代码 | 标准化替代 |
|------|------|------|------------|
| `draft-holmer-rmcat-transport-wide-cc-extensions-01` | TWCC，RTPFB FMT=15 | `src/rtc/rtcp_fb.zig` | RFC 8888 的 CCFB（FMT=11），尚未实现 |
| `draft-alvestrand-rmcat-remb-03` | REMB，PSFB FMT=15 | `src/rtc/rtcp_fb.zig` | 尚无完全等价的标准轨报文；保留部署兼容 |

## 更新规则

协议改动前使用全局 `rtc-protocol-engineering`（若可用）和本索引：

1. 确认代码当前基线，不把新 RFC 当成旧实现的描述。
2. 在 RFC Editor 核对 obsoletes/updates/obsoleted_by 关系。
3. 更新对应分类表中的实现范围、缺口与迁移目标。
4. 添加精确字节、截断输入、边界值和独立向量测试。
5. 同步 `doc/rtc/advanced.md`、`doc/status.md` 与 `doc/roadmap.md`。

## 自动检查

普通 Zig 构建不访问网络。RFC 元数据用独立检查维护：

```sh
python3 tools/check_rfc_status.py --offline  # schema 与文档覆盖，不联网
python3 tools/check_rfc_status.py            # 查询 RFC Editor 并核对替代链
```

联网模式会确认每个 migration 能从项目基线沿 `obsoleted_by` 到达当前 RFC，
且“现行标准”没有被新的 RFC 替代。GitHub Actions
`.github/workflows/rfc-status.yml` 每周运行一次，不阻塞普通代码推送。

## 验证层级

项目的证据按强度分开记录，不能互相冒充：

1. **官方向量**：RFC 附录/正文给出的字节或计算结果；
2. **独立脚本向量**：Python/Node 基于标准库独立生成，脚本随仓库保存；
3. **精确布局单元测试**：字段偏移、长度、截断、边界、篡改和状态错误；
4. **真实 loopback**：本机 UDP/TCP 读写，证明 socket 与状态机可运行；
5. **外部实现互通**：浏览器 WebRTC、C++ harness 或第三方协议栈，作为可选层，
   不作为默认构建依赖。

单元测试和 loopback 数量不能表述为真实浏览器或跨互联网 NAT/TURN 互通证明。
