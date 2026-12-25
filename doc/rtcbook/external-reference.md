# 外部参考源码

`rtc-zig` 的行为参考来自随书 C++ 仓库：

- GitHub：<https://github.com/davidapp/rtcbook>
- 默认分支：`main`
- 许可证：MIT，仅覆盖随书源码，不覆盖书籍正文、插图和版式

该仓库不复制、不打包、不上传到 `rtc-zig`，只通过 GitHub URL 或独立的
`../rtcbook` 工作副本作为外部参考存在。

## 获取参考源码

`testdata/rtcbook/` 已保留两份经 MIT 核验的课程样本（BMP 与 AVI），记录见
[`../../testdata/rtcbook/README.md`](../../testdata/rtcbook/README.md)。默认课程
不需要网络下载；其他样本文件或手工运行互通脚本时，在项目旁单独克隆：

```sh
git clone https://github.com/davidapp/rtcbook.git ../rtcbook
```

`../rtcbook` 是工作区外的独立仓库。不要把它复制进 `rtc-zig`，也不要把它的
文件加入 `git add`。更新时在该目录执行 `git pull`，即可持续跟随 GitHub 上的
最新源码。

## 文档路径约定

课程文档、源码注释和 `doc/rtcbook/reference-defects.md` 中的
`davidapp/rtcbook/<path>` 是外部 GitHub 仓库的路径标识，不是本仓库路径：

```text
https://github.com/davidapp/rtcbook/blob/main/<path>
```

| 文档中的逻辑路径 | GitHub 链接 |
|------------------|-------------|
| `davidapp/rtcbook/Common/Net/DTCPServer.cpp` | <https://github.com/davidapp/rtcbook/blob/main/Common/Net/DTCPServer.cpp> |
| `davidapp/rtcbook/ch01/03_HelloRTC/main.cpp` | <https://github.com/davidapp/rtcbook/blob/main/ch01/03_HelloRTC/main.cpp> |
| `davidapp/rtcbook/ch03/04_AVIPlayer/example.avi` | <https://github.com/davidapp/rtcbook/blob/main/ch03/04_AVIPlayer/example.avi> |
| `davidapp/rtcbook/Data/Image/24bit.bmp` | <https://github.com/davidapp/rtcbook/blob/main/Data/Image/24bit.bmp> |

需要直接阅读最新源码时使用 GitHub 链接，不要依赖文档中缓存的行号或旧副本。

## 许可证边界

- 随书 C++ 源码：MIT，见上游仓库的 `LICENSE`。
- 书籍正文、图片、排版：未随源码仓库开放，`rtc-zig` 不包含这些内容。
- `rtc-zig` 原创代码和文档：Apache-2.0 或 MIT 双许可，见根目录
  `LICENSE-APACHE`、`LICENSE-MIT` 与 `NOTICE`。

## 互通与基准向量

`tools/interop/` 保留了 C++ 互通 harness 源码和既有基准向量，方便以后在独立
克隆的参考仓库上做手工对照。开放式仓库的默认构建不依赖 `../rtcbook`，也不再
提供内置的 `zig build interop*` 目标，避免构建因缺少外部源码而失败。

既有向量位于：

- `src/protocol/hello_vectors.txt`
- `src/video/color_vectors.txt`
- `src/video/color_exact_vectors.txt`

协议或算法升级时，应同时运行 Zig 测试并在外部参考仓库上重新生成对照数据，再把
**生成出的测试向量**保存到本仓库；不要保存参考源码树。
