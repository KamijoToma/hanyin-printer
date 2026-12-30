#!/usr/bin/env python3
"""
汉印 HM-A300 / HM-A300E 校准尺照片分析工具（纯 Python 标准库 + macOS 自带 sips，无需第三方依赖）。

配套 `./hanyin calibrate` 打印的单页刻度使用：
  - 一页只包含本任务：左侧竖线 + 编号刻度 `k = 1..11`（`LINE` y = 80*k，线宽 4 点）+ 底部 `12-END` 粗带
  - 页高为 968 点（`! 0 200 200 968 1`），打印结束时页尾就停在热敏打印头上，不回退
  - 每根普通刻度中心在点坐标 `80*k + 1.5` 处；蓝挡条上沿对准点坐标 `dot_lip` 时，
    打印头到蓝挡条上沿的送纸距离为 `D_dots = 968 - dot_lip`

用法：
  # 显式指定刻度短线所在的像素 x 区间（避开左侧竖脊和右侧数字）与对应的刻度编号
  python3 tools/calibrate_photo.py photo.HEIC --tick-band 680 900 --ks 1,2,3,4,5,6,7,8,9,10,11 --y-range 850 3312

  # 自动模式：自动在图像左半部寻找成列的刻度线（适合竖拍、刻度在左侧的照片）
  python3 tools/calibrate_photo.py photo.HEIC --auto

  # 只列出扫描区间内横向暗线位置（方便手工挑选 --tick-band 范围）
  python3 tools/calibrate_photo.py photo.HEIC --list-bands 680 900
"""

import argparse
import json
import os
import struct
import subprocess
import sys
import tempfile

# Must match `CPCL.calibrationJob()` in Sources/HanyinCore/CPCL.swift
PAGE_HEIGHT_DOTS = 968
TICK_STEP_DOTS = 80
TICK_LINE_THICKNESS = 4


def load_rgb(path: str):
    """Convert HEIC/JPG/PNG to BMP via macOS `sips` (applies EXIF orientation) and return top-down RGB accessor."""
    with tempfile.TemporaryDirectory() as td:
        bmp_path = os.path.join(td, "img.bmp")
        r = subprocess.run(
            ["sips", "-s", "format", "bmp", path, "--out", bmp_path],
            capture_output=True, text=True,
        )
        if r.returncode != 0 or not os.path.exists(bmp_path):
            raise RuntimeError(f"sips 转换失败: {r.stderr.strip()}")
        raw = open(bmp_path, "rb").read()

    if raw[:2] != b"BM":
        raise RuntimeError("不是有效的 BMP 文件")
    off = struct.unpack_from("<I", raw, 10)[0]
    w, hr = struct.unpack_from("<ii", raw, 18)
    h = abs(hr)
    bpp = struct.unpack_from("<H", raw, 28)[0] // 8
    stride = ((w * bpp + 3) // 4) * 4
    top_down = hr < 0
    if bpp not in (3, 4):
        raise RuntimeError(f"不支持的 BMP 位深: {bpp * 8}bpp")

    def rgb(x: int, y: int):
        sy = y if top_down else (h - 1 - y)
        p = off + sy * stride + x * bpp
        b, g, rr = raw[p], raw[p + 1], raw[p + 2]
        return rr, g, b

    return w, h, rgb


def find_dark_bands(w, h, rgb, x0, x1, y0, y1, thresh=182, min_frac=0.45):
    """Find contiguous horizontal dark line bands in x range, returning (y_centroid, y_start, y_end)."""
    bands = []
    cur = []
    for y in range(max(0, y0), min(h, y1)):
        cnt = sum(1 for x in range(x0, x1) if sum(rgb(x, y)) / 3 < thresh)
        f = cnt / max(1, x1 - x0)
        if f >= min_frac:
            cur.append((y, f))
        elif cur:
            ys = sum(yy * ff for yy, ff in cur) / sum(ff for _, ff in cur)
            bands.append((ys, cur[0][0], cur[-1][0]))
            cur = []
    if cur:
        ys = sum(yy * ff for yy, ff in cur) / sum(ff for _, ff in cur)
        bands.append((ys, cur[0][0], cur[-1][0]))
    return bands


def find_blue_lip_y(w, h, rgb, xc, y_min, y_max, blue_diff=35):
    """Find blue plastic lip top edge (B - R > blue_diff) in columns around xc."""
    ys = []
    for x in range(max(0, xc - 60), min(w, xc + 60), 4):
        for y in range(max(0, y_min), min(h, y_max)):
            r, _, b = rgb(x, y)
            if b - r > blue_diff:
                ys.append(y)
                break
    if not ys:
        raise RuntimeError("在指定区域附近没有找到蓝色挡条，请调整 --tick-band 或 --y-range")
    ys.sort()
    mid = ys[len(ys) // 4 : len(ys) * 3 // 4] or ys
    return sum(mid) / len(mid)


def auto_find_tick_strip(w, h, rgb):
    """Best-effort search for the leftmost column band with >= 6 evenly spaced horizontal tick lines above the blue lip."""
    # Scan coarse vertical slices on left 45% of image width.
    candidates = []
    for x0 in range(int(w * 0.04), int(w * 0.35), max(20, w // 60)):
        x1 = x0 + max(60, w // 20)
        bands = find_dark_bands(w, h, rgb, x0, x1, int(h * 0.05), int(h * 0.92), min_frac=0.5)
        # Keep bands of plausible tick thickness (< 3% of image height)
        thin = [b for b in bands if (b[2] - b[1] + 1) < h * 0.03]
        if len(thin) >= 6:
            gaps = [thin[i + 1][0] - thin[i][0] for i in range(len(thin) - 1)]
            med_gap = sorted(gaps)[len(gaps) // 2]
            # Keep points with roughly uniform spacing relative to median gap
            uniform = [thin[0][0]]
            for b in thin[1:]:
                if abs((b[0] - uniform[-1]) - med_gap) < med_gap * 0.25:
                    uniform.append(b[0])
            if len(uniform) >= 6:
                candidates.append((x0, x1, len(uniform)))
    if not candidates:
        raise RuntimeError("--auto 未找到足够规整的刻度列，请改用 --tick-band 和 --ks 手动指定")
    # Prefer band closest to left (ticks are leftmost marks before labels) with high count
    candidates.sort(key=lambda c: c[0])
    return candidates[0][0], candidates[0][1]


def compute_d_from_ks_y(ks, ys, y_lip):
    """Linear fit y_px = a + b*k over given ticks; return (D_dots, k_lip, b, max_residual_dots)."""
    n = len(ks)
    sx, sy = sum(ks), sum(ys)
    sxx = sum(k * k for k in ks)
    sxy = sum(k * y for k, y in zip(ks, ys))
    b = (n * sxy - sx * sy) / (n * sxx - sx * sx)
    a = (sy - b * sx) / n
    k_lip = (y_lip - a) / b
    dot_lip = TICK_STEP_DOTS * k_lip + (TICK_LINE_THICKNESS / 2 - 0.5)  # thickness 4 -> center offset +1.5
    d_dots = PAGE_HEIGHT_DOTS - dot_lip
    max_res_dots = max(abs(y - (a + b * k)) / (b / TICK_STEP_DOTS) for k, y in zip(ks, ys))
    return d_dots, k_lip, b, max_res_dots


def main():
    ap = argparse.ArgumentParser(
        description="汉印 A300 单页刻度校准照片分析",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__,
    )
    ap.add_argument("image", help="照片路径 (HEIC / JPG / PNG)")
    ap.add_argument("--tick-band", nargs=2, type=int, metavar=("X0", "X1"),
                    help="刻度短线所在的像素 x 区间（避开左竖线和数字文字）")
    ap.add_argument("--ks", type=str,
                    help="--tick-band 内从上到下对应的刻度编号，如 1,2,3,...,11")
    ap.add_argument("--y-range", nargs=2, type=int, metavar=("Y0", "Y1"),
                    help="刻度的像素 y 搜索区间 [Y0, Y1]（上界停在蓝边阴影之上，避免把阴影算成刻度）")
    ap.add_argument("--margin", type=int, default=0,
                    help="在精确距离 D 基础上额外增加的易撕余量点数（默认 0，约 8 点 ≈ 1mm）")
    ap.add_argument("--auto", action="store_true", help="自动搜索左侧刻度列（适合竖拍）")
    ap.add_argument("--list-bands", nargs=2, type=int, metavar=("X0", "X1"),
                    help="只列出该 x 区间内横向暗带的像素 y 坐标，用于人工确定 --tick-band/--ks")
    args = ap.parse_args()

    w, h, rgb = load_rgb(args.image)
    print(f"图像尺寸: {w} x {h} (sips 已应用 EXIF 方向)")

    if args.list_bands:
        x0, x1 = args.list_bands
        bands = find_dark_bands(w, h, rgb, x0, x1, 0, h, min_frac=0.45)
        print(f"x∈[{x0},{x1}] 共检测到 {len(bands)} 条横向暗带:")
        for b in bands:
            print(f"  y_center={b[0]:.2f}  rows={b[1]}..{b[2]} (厚 {b[2]-b[1]+1}px)")
        return

    if args.auto:
        x0, x1 = auto_find_tick_strip(w, h, rgb)
        y0, y1 = args.y_range or (int(h * 0.05), int(h * 0.92))
        bands = find_dark_bands(w, h, rgb, x0, x1, y0, y1)
        # Exclude trailing thin shadow band if it's tiny right below last real tick
        bands = [b for b in bands if (b[2] - b[1] + 1) >= 6]
        print(f"自动选择 tick-band: [{x0}, {x1}]，检测到 {len(bands)} 根刻度线")
        # Assign sequential k starting from highest tick index guess: ticks k differ by 80 dot steps.
        # Infer step in pixels from median spacing, then match absolute k by assuming last clean line is k=11 or <=11.
        ks = list(range(1, len(bands) + 1))
        print(f"注意: --auto 默认按编号 1..{len(bands)} 对应从上到下；若顶部缺少前几根请用 --ks 指定真实编号，如 5,6,7,...")
    else:
        if not args.tick_band:
            ap.error("请提供 --tick-band X0 X1（或用 --auto 自动查找）")
        x0, x1 = args.tick_band
        y0, y1 = args.y_range or (0, int(h * 0.92))
        bands = find_dark_bands(w, h, rgb, x0, x1, y0, y1)

    if not args.ks and not args.auto:
        print("提示: 未给 --ks，默认按 1..N 对应从上到下检测到的暗带。")
    if args.ks:
        ks = [float(v) for v in args.ks.split(",")]
    elif args.auto:
        ks = [float(v) for v in ks]
    else:
        ks = [float(i + 1) for i in range(len(bands))]

    print(f"参与匹配的暗带数: {len(bands)}，ks 数量: {len(ks)}")
    for b in bands:
        print(f"  y_center={b[0]:.2f}  rows={b[1]}..{b[2]}")
    if len(bands) != len(ks):
        ap.error("检测到的暗带数量与 --ks 数量不一致。请用 --list-bands 查看暗带位置后调整 --tick-band / --y-range / --ks。")

    ys = [b[0] for b in bands]
    last_tick_y = bands[-1][0]
    xc = (x0 + x1) // 2
    y_lip = find_blue_lip_y(w, h, rgb, xc, int(last_tick_y) + 5, int(last_tick_y) + 500)

    # Automatically pick the local window closest to the lip that has minimal linear residual.
    # Paper curves upward away from camera, so global linear fit across curved sections biases D.
    best = None
    for size in range(3, len(ks) + 1):
        for i in range(0, len(ks) - size + 1):
            # Window must reach at least the second-to-last detected tick (stay near lip, avoid far curved sections).
            if i + size < len(ks) - 1:
                continue
            sub_k, sub_y = ks[i:i + size], ys[i:i + size]
            d_dots, k_lip, b, res_dots = compute_d_from_ks_y(sub_k, sub_y, y_lip)
            key = (round(res_dots, 1), -size, -i)
            if best is None or key < best[0]:
                best = (key, d_dots, k_lip, b, res_dots, sub_k)
    _, d_exact, k_lip, b, res_dots, fit_ks = best

    d_exact_round = int(round(d_exact, 0))
    d_with_margin = int(round(d_exact + args.margin, 0))
    out = {
        "拟合刻度窗口k": fit_ks,
        "窗口拟合最大残差_点": round(res_dots, 2),
        "局部像素比例_px每点": round(b / TICK_STEP_DOTS, 4),
        "蓝挡条像素y": round(y_lip, 1),
        "D_打印头到蓝挡条上沿_点数": round(d_exact, 1),
        "D_物理距离_毫米_按203dpi": round(d_exact * 25.4 / 203.0, 2),
        "推荐参数": {
            "面板_停止位置": 0,
            "连续紧凑流_tail_feed": 0,
            "tear_刚好到蓝边_点数": round(d_exact_round, 0),
            f"tear_含余量{args.margin}点_点数": d_with_margin,
        },
        "直接应用命令_服务运行时": {
            "设置tear": f"./hanyin send '{{\"set_tear_feed\":{d_with_margin}}}'",
            "紧凑流": "./hanyin send '{\"set_tail_feed\":0}'",
            "每次打完即可撕": f"./hanyin send '{{\"set_tail_feed\":{d_with_margin}}}'",
        },
    }
    print(json.dumps(out, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
