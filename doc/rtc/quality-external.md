# 外部质量工具验收方案（VMAF / PESQ / POLQA）

本文回答一个问题：**为什么本项目不自研 VMAF、PESQ、POLQA，以及如何用真实工具验收质量指标。**

结论先行：

| 指标 | 性质 | 本项目的做法 |
|------|------|--------------|
| PSNR / SSIM | 纯数学公式 | ✅ 自己实现并测试（`rtc/metrics.zig`），用 ffmpeg 交叉核对 |
| VMAF | 用主观数据训练出来的模型 | ❌ 不实现；输出 Y4M，用 `libvmaf` 打分 |
| PESQ (ITU-T P.862) | ITU 参考实现 + 专利/许可 | ❌ 不实现；输出 WAV，用 `pesq` 打分 |
| POLQA (ITU-T P.863) | 商业许可，无开源实现 | ❌ 不实现；只能调用持证工具 |

**核心原则**：能在外部工具里复现的数字，才写进验收报告。自己拼一个“像 VMAF 的分数”无法与任何第三方结果对比，比没有更糟。

---

## 1. 素材生成：`ch10/03_quality_tools`

```sh
zig build run -- run ch10/03_quality_tools -- --out qa
```

输出四个文件（`--out` 是前缀，默认 `quality`）：

| 文件 | 内容 |
|------|------|
| `qa_ref.y4m` | 640×360、30 fps、30 帧、I420（`C420jpeg`）参考视频 |
| `qa_dist.y4m` | 同内容：3×3 模糊 + ±6 噪声 + 移动的 48×48 平块（模拟丢包隐藏） |
| `qa_ref.wav` | 16 kHz 单声道 S16、3 s 扫频 + 音节包络 |
| `qa_dist.wav` | 同内容：15 ms 回声（0.2）+ 一阶低通 + 噪声 |

样例参数：`--width 640 --height 360 --frames 30`（宽高向下取偶数，最小 16）。

两个 Y4M 的色度平面恒为 128（纯灰度内容），所以 ffmpeg 会报 `u:inf v:inf`，**只有 Y 平面有比较意义**。素材完全确定：同一命令行每次生成的 SHA-256 相同（课程会打印前 4 字节）。

本机记录（Windows，Zig 0.17.0，默认参数）：

```
qa_ref.y4m   10,368,223 B
qa_dist.y4m  10,368,223 B
qa_ref.wav       96,044 B
qa_dist.wav      96,044 B
自算 PSNR   逐帧平均 22.97 dB / 序列 22.96 dB
```

---

## 2. 视频：VMAF 与 ffmpeg PSNR

### 2.1 工具要求

```sh
ffmpeg -hide_banner -filters | grep libvmaf
```

本机版本：`ffmpeg 7.0.1-full_build`（gyan.dev，`--enable-libvmaf`）。普通发行版 ffmpeg 可能**没有** libvmaf；没有时请安装带该组件的构建，不要退化成“自己实现”。

### 2.2 命令

```sh
# 1) VMAF：第一个输入是待测（distorted），第二个是参考
ffmpeg -hide_banner -i qa_dist.y4m -i qa_ref.y4m \
  -lavfi "libvmaf=model=version=vmaf_v0.6.1:log_fmt=json:log_path=vmaf.json" \
  -f null -

# 2) PSNR：同样先待测、后参考
ffmpeg -hide_banner -i qa_dist.y4m -i qa_ref.y4m \
  -lavfi psnr -f null -
```

`vmaf.json` 里有逐帧指标和 `pooled_metrics`，CI 里取 `pooled_metrics.vmaf.mean` 即可。

### 2.3 本机实测

| 输入 | 结果 |
|------|------|
| `qa_dist` vs `qa_ref` | **VMAF 67.728338** |
| `qa_ref` vs `qa_ref`（同一文件） | VMAF **99.914268** |
| ffmpeg PSNR（dist vs ref） | `y:22.960738`、`average:24.721651`、`u/v:inf` |
| 本课 `sequence` PSNR | **22.96 dB**（与 ffmpeg 一致） |
| 本课 `per-frame mean` PSNR | 22.97 dB（与 ffmpeg 差 0.01 dB，见下） |

两个需要记录的细节：

1. **“相同输入 = 100 分”并不成立。** 本机 `libvmaf` 对逐字节相同的 30 帧给出 99.914，首帧只有 97.43。原因是整数特征（`integer_vif_scale0 = 0.999979` 等）不是精确的 1.0。因此 CI 里不能写 `assert vmaf == 100`，应写 `vmaf >= 99.5` 作为“同一素材”的自检。
2. **逐帧平均 PSNR ≠ 序列 PSNR。** 本课早期只打印逐帧平均（22.97），ffmpeg 用整个序列的 MSE（22.960738）。现在课程同时打印两种，`sequence` 值应与 ffmpeg 的 `y:` 对齐；若要对齐逐帧值，用 `log_fmt=json` 取每帧 `psnr_y` 再平均。

### 2.4 阈值怎么用

公开的工程经验值（1080p、真实内容，仅作参考，不是规范）：

| VMAF | 判断 |
|------|------|
| ≥ 95 | 接近透明 |
| 90 – 95 | 好 |
| 80 – 90 | 可接受 |
| 70 – 80 | 明显可见损伤 |
| < 70 | 差 |

**合成素材不要套这张表**：本课的 `qa_dist` 是故意做坏的（模糊 + 噪声 + 平块），67.7 分是预期结果。对固定素材应做**回归门禁**：

```sh
python -c "import json,sys; m=json.load(open('vmaf.json'))['pooled_metrics']['vmaf']['mean']; sys.exit(0 if 66.5 <= m <= 69.0 else 1)"
```

即“与记录的基线相差不超过 ±1.5”，而不是“必须大于 90”。真实内容的画质门禁才使用上表。

---

## 3. 音频：PESQ（POLQA 见 3.4）

### 3.1 工具要求

推荐 Python 包（ITU-T P.862 参考实现的封装）：

```sh
python -m pip install pesq numpy
python -c "from pesq import pesq; print('ok')"
```

本机记录：`pesq 0.0.4`、Python 3.14、NumPy。

### 3.2 命令

```sh
python - <<'PY'
import wave
import numpy as np
from pesq import pesq


def read(path):
    with wave.open(path, "rb") as handle:
        assert handle.getnchannels() == 1, "PESQ expects mono"
        assert handle.getsampwidth() == 2, "PESQ expects 16-bit"
        rate = handle.getframerate()
        data = np.frombuffer(handle.readframes(handle.getnframes()), dtype="<i2")
    return rate, data


rate, reference = read("qa_ref.wav")
_, degraded = read("qa_dist.wav")
assert len(reference) == len(degraded)

mode = "wb" if rate == 16000 else "nb"   # P.862: nb=8 kHz, wb=16 kHz
print("mode", mode, "MOS-LQO", pesq(rate, reference, degraded, mode))
PY
```

约束：

- 采样率只支持 8 kHz（`nb`）或 16 kHz（`wb`），其他采样率需要先重采样；
- 单声道、16-bit、参考与待测**等长且时间对齐**；
- PESQ 是**侵入式**指标，必须有参考信号（不能只看接收端）。

### 3.3 本机实测与“合成语音”的限制

```
qa_ref.wav / qa_dist.wav  →  mode wb, MOS-LQO 1.0149
```

这个 1.01 **没有质量意义**：PESQ 的感知模型与时间对齐是为**语音**设计的，本课的素材是带音节包络的扫频信号（不是语音），会被判成“完全不同的内容”。它只证明工具链跑通、参数正确。

要做有意义的音频验收，请把 `qa_ref.wav` 换成真实录音（16 kHz 单声道 S16、无静音裁剪错误），再生成同样处理链的 `qa_dist.wav`，然后重复上面的命令。`ch10/03_quality_tools` 的降质链（回声/低通/噪声）可以直接作为参考的“已知损伤”来源，也可以用你自己的编解码器输出。

PESQ 的经验阈值（MOS-LQO，1.0–4.5，仅参考）：

| MOS-LQO | 判断 |
|---------|------|
| ≥ 4.0 | 优 |
| 3.5 – 4.0 | 良 |
| 3.0 – 3.5 | 可接受 |
| < 3.0 | 差 |

### 3.4 POLQA 为什么不在这里

POLQA（ITU-T P.863）是商业许可算法，**没有公开参考实现**，合法的实现需要向 OPTICOM 等授权方购买。本项目不做以下事情：

- 不实现“近似 POLQA”；
- 不把 PESQ 的结果改名为 POLQA；
- 不在仓库里放任何未授权的 POLQA 二进制。

需要 POLQA 时，验收方案是：把 `qa_ref.wav` / `qa_dist.wav` 交给持证工具（通常提供命令行或 SDK），记录工具名称、版本、许可与命令，再把 MOS-LQO 写进报告。这也是本仓库对所有“需要模型/许可”的指标的统一态度。

---

## 4. 一次完整的验收流程

```sh
# 1. 生成确定性素材
zig build run -- run ch10/03_quality_tools -- --out qa

# 2. 视频：VMAF + PSNR
ffmpeg -hide_banner -i qa_dist.y4m -i qa_ref.y4m \
  -lavfi "libvmaf=model=version=vmaf_v0.6.1:log_fmt=json:log_path=vmaf.json" -f null -
ffmpeg -hide_banner -i qa_dist.y4m -i qa_ref.y4m -lavfi psnr -f null - 2>&1 | grep "PSNR y"

# 3. 音频：PESQ（合成素材只做工具链自检）
python - <<'PY'
import wave, numpy as np
from pesq import pesq
def read(p):
    with wave.open(p, "rb") as w:
        return w.getframerate(), np.frombuffer(w.readframes(w.getnframes()), dtype="<i2")
fs, ref = read("qa_ref.wav"); _, deg = read("qa_dist.wav")
print("PESQ", pesq(fs, ref, deg, "wb"))
PY

# 4. 门禁（示例）：同素材自检 + 回归基线
python -c "import json,sys; m=json.load(open('vmaf.json'))['pooled_metrics']['vmaf']['mean']; print('VMAF',m); sys.exit(0 if 66.5 <= m <= 69.0 else 1)"
```

CI 里先探测工具，缺失时**跳过并明确打印**，不要静默通过：

```sh
ffmpeg -hide_banner -filters 2>/dev/null | grep -q libvmaf || echo "SKIP: ffmpeg without libvmaf"
python -c "import pesq" 2>/dev/null || echo "SKIP: pip install pesq"
```

---

## 5. 局限

1. 素材是合成的、纯灰度的、无真实运动/纹理；VMAF 分数不能外推到真实视频。
2. VMAF 依赖模型版本（本方案固定 `vmaf_v0.6.1`）；换模型必须同时换基线。
3. PESQ 只适用于语音；音乐/音效应使用 ViSQOL 等工具。
4. PESQ/POLQA 都是侵入式的，需要参考信号与时间对齐；实时通话里通常只能在测试床采集。
5. 整数 VMAF 对相同输入也可能给出略低于 100 的分数，见 §2.3。
6. `u:inf v:inf` 是素材特性（恒定色度），不代表 ffmpeg 计算错误。

---

## 6. 与本仓库其他文档的关系

- `doc/rtc/advanced.md` §5.2/5.3：指标章节的概览；
- `doc/status.md` “已知未解决的问题”：本方案登记为“需要外部工具”，不计入自研范围；
- `src/rtc/metrics.zig`：自己实现的 PSNR/SSIM（含 8×8 均匀块 SSIM 的偏差说明）。
