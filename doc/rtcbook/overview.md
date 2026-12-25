# 《RTC程序设计：实时音视频权威指南》概览

## 元信息

| 项目 | 内容 |
|------|------|
| 书名 | RTC程序设计：实时音视频权威指南 |
| 作者 | 戴维 |
| 出版社 | 电子工业出版社（博文视点） |
| 出版时间 | 2024 年 3 月 |
| ISBN | 9787121472220 |
| 页数 | 376 页 |
| 定价 | 108 元 |
| 随书源码 | <https://github.com/davidapp/rtcbook>（MIT） |
| 书籍正文许可 | 未随源码仓库开放；本仓库不包含正文、插图或版式 |

出版页作者简介属于外部元数据，未作为任何课程实现或算法结论的依据。

## 全书目录

### 第 1 章 信息与传输

- 1.1 背景介绍
  - 1.1.1 电报与无线电
  - 1.1.2 计算机与互联网
  - 1.1.3 主流平台简介
  - 1.1.4 跨平台开发
- 1.2 二进制世界
  - 1.2.1 一切皆比特
  - 1.2.2 字节管理类
  - 1.2.3 BufferViewer
- 1.3 文本表示
  - 1.3.1 ASCII 到 GBK
  - 1.3.2 Unicode 与 UTF-8
  - 1.3.3 TextViewer
- 1.4 网络编程
  - 1.4.1 网络协议
  - 1.4.2 Socket 与线程模型
  - 1.4.3 HelloRTC 服务器
  - 1.4.4 HelloRTC 客户端

### 第 2 章 视频帧与采集

- 2.1 像素与图像
  - 2.1.1 视觉物理
  - 2.1.2 像素与颜色空间
  - 2.1.3 位图与视频帧
- 2.2 视频采集设备
  - 2.2.1 采集设备枚举
  - 2.2.2 图像采集参数
  - 2.2.3 设备的热插拔通知
- 2.3 平台采集接口
  - 2.3.1 Windows 视频采集
  - 2.3.2 macOS/iOS 视频采集
  - 2.3.3 Android 视频采集
  - 2.3.4 屏幕流与外部源
- 2.4 编码前处理
  - 2.4.1 时间戳与计时
  - 2.4.2 旋转角与朝向
  - 2.4.3 视频前处理
  - 2.4.4 管理视频帧

### 第 3 章 视频渲染

- 3.1 视频渲染基础
  - 3.1.1 渲染设备
  - 3.1.2 渲染技术
  - 3.1.3 渲染流水线
- 3.2 平台渲染接口
  - 3.2.1 Windows 渲染
  - 3.2.2 macOS/iOS 渲染
  - 3.2.3 Android 渲染
  - 3.2.4 Linux 渲染
- 3.3 跨平台渲染
  - 3.3.1 OpenGL 编程
  - 3.3.2 着色器编程
- 3.4 数字图像与视频
  - 3.4.1 视频格式简介
  - 3.4.2 AVI 文件格式

### 第 4 章 音频采集

- 4.1 声音与音频帧
  - 4.1.1 声音的物理属性
  - 4.1.2 数字化音频
  - 4.1.3 WAV 文件与播放
- 4.2 音频采集设备
  - 4.2.1 采集设备枚举
  - 4.2.2 音量与静音
  - 4.2.3 设备变更通知
  - 4.2.4 音频路由选择
- 4.3 平台采集接口
  - 4.3.1 Windows 音频数据采集
  - 4.3.2 macOS/iOS 音频数据采集
  - 4.3.3 Android 音频数据采集
- 4.4 音频预处理
  - 4.4.1 回声消除 AEC
  - 4.4.2 自动增益控制 AGC
  - 4.4.3 主动噪声抑制 ANS
  - 4.4.4 语音活动检测 VAD

### 第 5 章 音频渲染

- 5.1 音频渲染基础
  - 5.1.1 数字音频简介
  - 5.1.2 音频渲染设备
  - 5.1.3 音画同步
- 5.2 平台渲染接口
  - 5.2.1 Windows 音频渲染
  - 5.2.2 macOS 音频渲染
  - 5.2.3 iOS 音频渲染
  - 5.2.4 Android 音频渲染
- 5.3 高级音频渲染
  - 5.3.1 混音与均衡
  - 5.3.2 重采样
  - 5.3.3 空间音频
  - 5.3.4 音效技术

### 第 6 章 编解码压缩技术

- 6.1 文本压缩
  - 6.1.1 文本压缩简介
  - 6.1.2 霍夫曼编码
  - 6.1.3 Deflate 编解码
- 6.2 图像压缩
  - 6.2.1 图像压缩简介
  - 6.2.2 JPEG 文件格式
  - 6.2.3 JPEG 解码
- 6.3 视频编解码
  - 6.3.1 视频编解码器
  - 6.3.2 MP4 文件格式
  - 6.3.3 比特率调整算法
- 6.4 音频编解码
  - 6.4.1 音频编解码器
  - 6.4.2 MP3 文件格式
  - 6.4.3 Opus 编解码

### 第 7 章 信令与媒体协商

- 7.1 信令技术
  - 7.1.1 信令通道
  - 7.1.2 WebRTC 基础概念
  - 7.1.3 RTC 信令设计
  - 7.1.4 配置与连接点获取
- 7.2 媒体描述
  - 7.2.1 SDP 格式
  - 7.2.2 SDP Offer
  - 7.2.3 SDP Answer
- 7.3 媒体建连
  - 7.3.1 STUN
  - 7.3.2 TURN
  - 7.3.3 ICE
  - 7.3.4 DTLS
- 7.4 发布订阅
  - 7.4.1 RTP
  - 7.4.2 RTCP
  - 7.4.3 SCTP

### 第 8 章 传输控制优化

- 8.1 拥塞控制
  - 8.1.1 带宽探测
  - 8.1.2 GCC 算法
  - 8.1.3 BBR 算法
- 8.2 弱网降级
  - 8.2.1 弱网识别
  - 8.2.2 分级策略
  - 8.2.3 性能降级
- 8.3 抖动缓存与平滑发送
  - 8.3.1 NetEQ
  - 8.3.2 Pacer
- 8.4 错误恢复
  - 8.4.1 超时重传
  - 8.4.2 前向纠错

### 第 9 章 可扩展架构

- 9.1 应用概览
  - 9.1.1 实时通话
  - 9.1.2 会议与教育
  - 9.1.3 游戏语音与虚拟现实
- 9.2 流水线
  - 9.2.1 Node
  - 9.2.2 典型流水线
- 9.3 服务端架构
  - 9.3.1 媒体服务器
  - 9.3.2 高可用网络
  - 9.3.3 全球化部署
- 9.4 网络设备

### 第 10 章 评价指标

- 10.1 总体指标
  - 10.1.1 成功类指标
  - 10.1.2 延迟类指标
  - 10.1.3 卡顿类指标
  - 10.1.4 指标拆解与归因
- 10.2 视频质量评估
  - 10.2.1 客观评测
  - 10.2.2 主观评测
- 10.3 音频质量评估
  - 10.3.1 客观评测
  - 10.3.2 主观评测
- 10.4 网络质量评估
  - 10.4.1 弱网测试标准
  - 10.4.2 弱网测试工具
- 10.5 性能与稳定性
  - 10.5.1 性能指标
  - 10.5.2 稳定性指标

### 附录

- A. 习题答案
- B. COM 编程基础
- C. 构建工具 CMake
- D. 调试技巧
- E. 编程环境
- F. JNI 基础
- G. RTC 术语
- H. WTL 简介
- I. 索引

## 上游仓库结构

随书 C++ 源码位于外部仓库
<https://github.com/davidapp/rtcbook>，本仓库不内置该源码树。下文路径均相对于
该仓库根目录；路径映射与取样方式见
[`external-reference.md`](external-reference.md)。

```text
Common/
  Base/      DTypes, DBuffer, DFile, DPath, DMsgQueue, DTime, DTimer, DUTF8, DUtil, DXP, DAtomic
  Net/       DTCP, DTCPServer, DTCPClient, DUDP, I/O completion port, select
  Protocol/  DHelloProtocol, DHelloServer, DHelloClient
  Video/     DVideoFrame, DVideoI420, DVideoFormat, DVideoColor, DRenderQueue, DVideoCapture
  File/      DBmpFile, DJpegFile, DAVIFile, DMP4File, DFLVFile, DZipFile
  COMBridge/ Windows DirectShow camera
  OCBridge/  macOS/iOS AVFoundation camera and paths
ch01/        00_HelloWorld, 01_BufferViewer, 02_TextViewer, 03/04_HelloRTC
ch02/        01_BitmapViewer, 02/03/04 capture devices, time/clock demos
ch03/        01_RenderQueue, 02_Render (win/mac), 03_GLUT, 04_AVIPlayer
ch04/        02_AudioDevice (ios/mac)
Data/        I420 frame sample, 24-bit BMP
Ref/libyuv/  reference YUV routines (not part of the book code)
Third/       FFmpeg wrapper, OpenH264 binaries/headers
WTL/         Windows Template Library
Test/        Base and Net test drivers
```

## 覆盖范围分析

上游仓库只包含 **第 1-4 章** 的工程，而且第 4 章两个工程只枚举音频设备；第 5-10
章没有随书工程。仅凭当前可核验材料不能判断书籍正文的具体写法，因此项目只把目录
标题作为学习主题，不把自选算法或课程设计归给书籍正文。这对 Zig 项目有两个直接影响：

1. 上游有源码的部分可以对可观察行为做对照（端口、协议、像素格式、时间戳、文件格式）。
2. 没有上游工程的章节需要自行设计可运行的实验。项目当前自选实现状态：
   - 第 4 章：项目原创 WAV、音频设备/采集、AGC/VAD，以及 AEC（项目自选 NLMS）
     和 ANS（项目自选谱减法）合成实验。
   - 第 5 章：项目原创音频渲染、混音/重采样和 A/V 同步实验。
   - 第 6 章：Deflate（`std.compress.flate`）、baseline JPEG、MP4 样本表、H.264（运行时 OpenH264）；Opus/MP3 未做。
   - 第 7 章：SDP、STUN、ICE、TURN、DTLS/X.509、SRTP/SRTCP、RTP/RTCP、反馈与 SCTP/DataChannel 均有可运行课程；包含真实 UDP/TCP loopback、ICE restart/TCP、TURN 认证/TCP allocation/事务缓存/入站 TCP peer/最小 TLS 1.2 控制连接、SCTP AUTH/多路径/重配置、证书链、IPv4/IPv6 SAN、nameConstraints、basic OCSP、间接/delta CRL 与 SRTP 官方向量。SCTP I-DATA、OCSP 委托 responder/Nonce/HTTP 与 TLS 1.3 等完整 TLS 能力仍未做。
   - 第 8 章：延迟+丢包拥塞控制、Pacer、抖动缓存、NACK/FEC，均用可注入的模拟链路验证；BBR/NetEQ 细节未做。
   - 第 9-10 章：流水线背压、Mesh/SFU/MCU 成本、真实 3 客户端 UDP 回环、会话指标、PSNR/SSIM；VMAF/PESQ 通过课程输出素材交给外部工具验收，不内嵌重实现。

## 与 Zig 0.17 的关系

外部 `davidapp/rtcbook` C++ 示例使用 `std::thread`、`std::mutex`、BSD Socket、
平台采集/渲染 API。Zig 0.17 的对应关系不是一一对应：

- 线程、互斥量、队列、网络、文件、时间都围绕 `std.Io` 重新组织。
- `std.net` 已移除，网络在 `std.Io.net`。
- `std.fs` 是兼容层，实际实现位于 `std.Io.Dir` / `std.Io.File`。
- `std.time` 只保留常量与 epoch 工具；时钟与睡眠在 `std.Io.Clock` / `std.Io.sleep`。
- `std.ArrayList` 是无托管容器，追加操作显式传入分配器。

这些差异的完整清单见 [`../zig/0.17-notes.md`](../zig/0.17-notes.md)。
