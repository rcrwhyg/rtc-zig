# DTLS、X.509 与 SRTP RFC

> 元数据核对：2026-12-25。本文记录项目映射，不替代 RFC 原文。

## DTLS 与 TLS 1.2 套件

| 文档 | 状态与角色 | 当前实现 | 缺口 / 下一步 |
|------|------------|----------|---------------|
| [RFC 6347](https://www.rfc-editor.org/rfc/rfc6347) | 项目基线 DTLS 1.2；已被 RFC 9147 替代 | 记录层、握手头/分片/重组/重传、cookie、X25519、PRF、AES-GCM、Finished、ECDSA 认证；`src/rtc/dtls*.zig` | 仅课程所需握手子集；0-RTT、会话恢复、完整 alert/状态机未做 |
| [RFC 9147](https://www.rfc-editor.org/rfc/rfc9147) | 现行 DTLS 1.3 | 计划 | 与 DTLS 1.2 分离的迁移阶段；不能在同一实现中静默替换 |
| [RFC 5288](https://www.rfc-editor.org/rfc/rfc5288) | 现行 TLS AES-GCM 套件，已由 [RFC 9325](https://www.rfc-editor.org/rfc/rfc9325)/RFC 10015 更新 | DTLS 1.2 AES-128-GCM nonce/AAD/record；`src/rtc/dtls.zig` | 只实现课程套件与固定 SHA-256/PRF 路径 |
| [RFC 4492](https://www.rfc-editor.org/rfc/rfc4492) | 项目基线 ECC TLS 扩展；已被 [RFC 8422](https://www.rfc-editor.org/rfc/rfc8422) 和后续 [RFC 9846](https://www.rfc-editor.org/rfc/rfc9846) 替代 | ECDHE_ECDSA ServerKeyExchange 与 P-256/SHA-256 签名；`ch07/15_dtls_auth` | 其他曲线/签名与 TLS 1.3 消息不同，另立迁移 |
| [RFC 5246](https://www.rfc-editor.org/rfc/rfc5246) | TLS 1.2 基线，已被 RFC 8446 替代 | 最小 TLS 1.2 server：`ECDHE_ECDSA_AES_128_GCM_SHA256`、X25519、P-256、Finished、应用记录与 close_notify；`src/rtc/tls_server.zig` | 仅 TURN 控制连接教学适配；不支持会话恢复、重协商、ALPN、客户端证书和 TLS 1.3 |
| [RFC 7748](https://www.rfc-editor.org/rfc/rfc7748) | 现行 Informational | X25519 密钥交换；RFC 向量测试 | 未实现 X448 |

## X.509 与撤销状态

| 文档 | 状态与角色 | 当前实现 | 缺口 / 下一步 |
|------|------------|----------|---------------|
| [RFC 5280](https://www.rfc-editor.org/rfc/rfc5280) | 现行 X.509/CRL Profile，已由多个 RFC 更新 | 最小 P-256 DER 解析/生成、自签名、链验证、有效期、basicConstraints、keyUsage、pathLen、SAN（IPv4/IPv6/URI/DNS）、dNS/URI/iPAddress nameConstraints、basic OCSP、直接/间接 CRL、CRLNumber、DeltaCRLIndicator、IssuingDistributionPoint 与 CertificateIssuer；`src/rtc/x509.zig` | directoryName constraints、完整 DER Name、多算法、OCSP 委托 responder/EKU/Nonce/HTTP 未做 |
| [RFC 6960](https://www.rfc-editor.org/rfc/rfc6960) | 现行 OCSP，已由 [RFC 9654](https://www.rfc-editor.org/rfc/rfc9654) 更新 | basic OCSP 响应解析/生成；CertID 的 SHA-1/SHA-256、issuerNameHash、issuerKeyHash；good/revoked/unknown；thisUpdate/nextUpdate；ECDSA-SHA256 签发者签名；`ch07/19_dtls_chain` | OCSP 请求与 HTTP 传输、委托 responder 的 EKU 授权、响应内证书链、响应扩展和 RFC 9654 Nonce 未做 |
| [RFC 9654](https://www.rfc-editor.org/rfc/rfc9654) | 现行 OCSP Nonce 更新，替代 RFC 8954，更新 RFC 6960 | 计划 | Nonce 编码/长度/随机性及请求响应绑定 |

## SRTP / SRTCP

| 文档 | 状态与角色 | 当前实现 | 缺口 / 下一步 |
|------|------------|----------|---------------|
| [RFC 3711](https://www.rfc-editor.org/rfc/rfc3711) | 现行 SRTP；已由 RFC 5506/6904/[RFC 9335](https://www.rfc-editor.org/rfc/rfc9335) 更新 | AES-CM/HMAC-SHA1-80、SRTCP、KDF、重放窗口、ROC、MKI、非零 KDR；`src/rtc/srtp.zig` | AES-f8、完整 header-extension 加密与自动 KeySchedule 集成未做 |
| [RFC 5764](https://www.rfc-editor.org/rfc/rfc5764) | 现行 DTLS-SRTP；已由 [RFC 7983](https://www.rfc-editor.org/rfc/rfc7983)/[RFC 9443](https://www.rfc-editor.org/rfc/rfc9443) 更新 | `EXTRACTOR-dtls_srtp` 导出与 client/server 密钥切分；`ch07/12_srtp` | 未实现 DTLS/SRTP/STUN 多路复用分派 |
| [RFC 7714](https://www.rfc-editor.org/rfc/rfc7714) | 现行 AES-GCM SRTP/SRTCP | AES-128/256-GCM、nonce/AAD、E=0/1 tagging、MKI 布局；`ch07/14_srtp_gcm` | 已逐字节验证 §16/§17 官方向量；尚未自动接入 `KeySchedule` |
| [RFC 6188](https://www.rfc-editor.org/rfc/rfc6188) | 现行 AES-192/256 SRTP | AES-256-CM KDF；Node 独立向量 | 只覆盖课程需要路径 |

## 项目边界

- 当前安全层面向协议课程与向量验证，不构成通用 TLS/DTLS 库，也不应直接作为
  公网生产实现。
- X.509 证书链与 DTLS 认证已经实现；文档中旧的“证书链未实现”描述不再适用。
- 任何密钥长度、nonce、AAD 或认证覆盖范围改动，都必须同时更新 RFC 官方向量
  或独立脚本，并保留负向篡改测试。
