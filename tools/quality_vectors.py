#!/usr/bin/env python3
"""Independent PSNR/SSIM vectors for src/rtc/metrics.zig.

    python tools/quality_vectors.py

SSIM uses the same convention as the Zig code: non-overlapping 8x8 blocks,
uniform weights, C1 = (0.01*255)^2 and C2 = (0.03*255)^2. It is not the
11x11 Gaussian variant used by ffmpeg, so cross-tool values will differ.
"""

import math


def psnr(a: list[int], b: list[int]) -> float:
    mse = sum((x - y) ** 2 for x, y in zip(a, b)) / len(a)
    return math.inf if mse == 0 else 10 * math.log10(255 * 255 / mse)


def ssim(a: list[int], b: list[int], width: int, height: int) -> float:
    c1 = (0.01 * 255) ** 2
    c2 = (0.03 * 255) ** 2
    total = 0.0
    blocks = 0
    for block_y in range(0, height - 7, 8):
        for block_x in range(0, width - 7, 8):
            xs = []
            ys = []
            for row in range(block_y, block_y + 8):
                for column in range(block_x, block_x + 8):
                    xs.append(a[row * width + column])
                    ys.append(b[row * width + column])
            mean_x = sum(xs) / 64
            mean_y = sum(ys) / 64
            variance_x = sum((v - mean_x) ** 2 for v in xs) / 64
            variance_y = sum((v - mean_y) ** 2 for v in ys) / 64
            covariance = sum((xs[i] - mean_x) * (ys[i] - mean_y) for i in range(64)) / 64
            total += ((2 * mean_x * mean_y + c1) * (2 * covariance + c2)) / (
                (mean_x * mean_x + mean_y * mean_y + c1) * (variance_x + variance_y + c2)
            )
            blocks += 1
    return total / blocks


def main() -> None:
    print("psnr_zeros_10", repr(psnr([0] * 16, [10] * 16)))

    ramp = list(range(64))
    ramp_plus = [min(255, value + 1) for value in ramp]
    print("psnr_ramp", repr(psnr(ramp, ramp_plus)))
    print("ssim_ramp", repr(ssim(ramp, ramp_plus, 8, 8)))
    print("ssim_same", repr(ssim(ramp, ramp, 8, 8)))
    print("ssim_rev", repr(ssim(ramp, list(reversed(ramp)), 8, 8)))


if __name__ == "__main__":
    main()
