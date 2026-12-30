#!/usr/bin/env python3
"""
postmark_compare.py — pixel-level comparison of our rendered 邮政日戳 (192×192 1-bit, 203 dpi =
8 dots/mm) against photos/scans of real China Post date stamps.

Layout assumed (YZ/T 0184—2022): single ring; 行政区划地名 on the upper arc; YYYY.MM.DD.HH across
the middle; 局所名 lower-left; 日戳序号 lower-right.

    python3 tools/postmark_compare.py /tmp/pm-ours.png REF... [--rotate-deg N] [--out build/postmark-compare]

Per reference the tool
  1. loads it (EXIF-transposed) and computes an ink score: per channel, how much darker than the
     local background (1/16 block median) a pixel is, maximum over channels — red, black or blue
     ink on white or kraft paper all end up bright on a flat ~0 background;
  2. finds the ring: HoughCircles (σ = 3 blur so dashed rings become continuous) on a ≤1600 px copy,
     candidates ranked by ring support (fraction of the circumference covered by ink within ±2 px)
     minus the ink fraction just inside/outside the ring (a true ring is thin), then the
     winner is refined at full resolution with algebraic least-squares circle fits (Kasa) — first
     through the midpoints of the ring's radial ink runs, then through the ring's own pixels within
     ±0.75 stroke widths of that circle;
  3. estimates the rotation: the angle in ±45° that maximises the concentration of the horizontal
     projection of the ink in the central rectangle (|x − cx| < 0.45 r, |y − cy| < 0.30 r) — the
     date row is the only straight horizontal line there, so its rows collapse into a narrow peak
     once it is level (--rotate-deg overrides, counter-clockwise positive);
  4. normalises: rotates about the ring centre, crops a square scaled so the ring's stroke-centre
     radius lands where ours has it, resamples to 768×768 (4 px per dot; INTER_AREA down / linear
     up) and binarises at Otsu of the rotated crop, raised above the paper texture (1.2× the 99th
     percentile just outside the ring, capped at half the ring's ink). `norm-<name>.png` is that
     binary at 192;
  5. measures ours and every reference on the same 768 grid, lengths in printer dots:
       ring    stroke width = FWHM of the radial ink-score profile at 72 angles (mean / min / max,
               independent of the binary threshold); circularity = minor/major axis of the ellipse
               fitted to the ring ink at native resolution (1 = perfect circle)
       bands   the ring is removed per angle (FWHM inner edge − 0.5 dot); isolated texture
               blobs are dropped (components < 5 dot² not touching a bigger one);
               the date rows are the row range of the substantial components (≥ 5 dot²) in the
               middle of the disc; components lying mostly in those rows are the date, the rest are
               upper or lower arc by centroid height. Each band's horizontal projection (rows with
               ≥ 2 % of its peak) gives centre y and height in % of Ø; stroke width = 4 × (mean
               distance transform over the band's ink) − 2 px, in dots (exact for straight strokes
               on the 4× grid); ink % = ink / disc area within the band's rows; the arcs also get
               mean radius (% of ring radius) and angular span (2nd–98th percentile of pixel
               angle), the date its width in % of Ø;
       XOR     inside the ring after normalisation, best over ±2 px shifts in x and y.
Outputs (3× for viewing): overlay-<name>.png (reference red, ours blue, both dark), xor-<name>.png,
norm-<name>.png, bands-<name>.png (band assignment over the grey score), plus summary.png,
metrics.json, table.md and the Markdown table on stdout. Ø = the 192-dot square, r = ring radius.
"""

import argparse
import json
import math
import os
import sys

import cv2
import numpy as np
from PIL import Image, ImageOps

SIZE = 192            # our stamp, dots (24 mm at 203 dpi)
GRID = 4              # measurement grid, px per dot
N = SIZE * GRID       # 768
OUT_SCALE = 3         # viewing upscale of the output images
ANGLES = 72
UPPER, DATE, LOWER = 1, 2, 3


# ----------------------------------------------------------------------------------------------- utils

def otsu(values):
    v = np.clip(np.asarray(values, dtype=np.float32), 0, 255).astype(np.uint8).reshape(-1, 1)
    t, _ = cv2.threshold(v, 0, 255, cv2.THRESH_BINARY + cv2.THRESH_OTSU)
    return float(t)


def window(img, cx, cy, half):
    """Square window of side 2·half centred on (cx, cy); parts outside the image are edge-replicated.
    Returns (win, x0, y0): image coordinates = window coordinates + (x0, y0)."""
    x0, y0 = int(round(cx)) - half, int(round(cy)) - half
    h, w = img.shape[:2]
    xa, ya, xb, yb = max(0, x0), max(0, y0), min(w, x0 + 2 * half), min(h, y0 + 2 * half)
    win = np.pad(img[ya:yb, xa:xb], ((ya - y0, y0 + 2 * half - yb), (xa - x0, x0 + 2 * half - xb)), mode="edge")
    return win, x0, y0


def kasa(x, y):
    """Algebraic least-squares circle fit; returns (cx, cy, r)."""
    x, y = np.asarray(x, np.float64), np.asarray(y, np.float64)
    A = np.column_stack([x, y, np.ones_like(x)])
    D, E, F = np.linalg.lstsq(A, -(x * x + y * y), rcond=None)[0]
    cx, cy = -D / 2, -E / 2
    return float(cx), float(cy), float(math.sqrt(max(cx * cx + cy * cy - F, 1e-9)))


def load_score(path, channel="auto"):
    """Flat-fielded ink score (float32, 0 = paper … 255 = dense ink) of any PIL-readable image."""
    arr = np.asarray(ImageOps.exif_transpose(Image.open(path)))
    if arr.ndim == 3 and arr.shape[2] == 4:
        arr = arr[:, :, :3]
    img = arr.astype(np.float32)
    if img.ndim == 3:
        if channel == "min":
            img = img.min(axis=2)
        else:
            if channel == "lum":
                img = img @ np.array([0.299, 0.587, 0.114], dtype=np.float32)
            else:  # auto: darkest channel relative to the local background
                return np.clip(local_background(img) - img, 0, 255).max(axis=2)
    return np.clip(local_background(img) - img, 0, 255)


def local_background(img):
    h, w = img.shape[:2]
    small = cv2.resize(img, (max(2, w // 16), max(2, h // 16)), interpolation=cv2.INTER_AREA)
    small = cv2.medianBlur(small, 5)
    return cv2.resize(small, (w, h), interpolation=cv2.INTER_LINEAR)


def radial_profile(b, cx, cy, r, half_span, near, n=ANGLES, step=0.25):
    """Walk the radius at n angles from r − half_span to r + half_span and return, per angle, the
    width of the ink run nearest to r (0 if no ink within ±near), its inner and its outer radius."""
    h, w = b.shape
    rr = np.arange(-half_span, half_span + step / 2, step)
    i_mid = int(np.argmin(np.abs(rr)))
    widths, inner, outer = np.zeros(n), np.full(n, np.nan), np.full(n, np.nan)
    for i, t in enumerate(np.linspace(0, 2 * np.pi, n, endpoint=False)):
        x = np.round(cx + (r + rr) * math.cos(t)).astype(int)
        y = np.round(cy + (r + rr) * math.sin(t)).astype(int)
        ok = (x >= 0) & (x < w) & (y >= 0) & (y < h)
        line = np.zeros(rr.shape, bool)
        line[ok] = b[y[ok], x[ok]]
        i0 = i_mid
        if not line[i0]:
            j = np.where(line & (np.abs(rr) <= near))[0]
            if len(j) == 0:
                continue
            i0 = j[np.argmin(np.abs(rr[j]))]
        a = z = i0
        while a > 0 and line[a - 1]:
            a -= 1
        while z < len(line) - 1 and line[z + 1]:
            z += 1
        widths[i], inner[i], outer[i] = (z - a + 1) * step, r + rr[a], r + rr[z]
    return widths, inner, outer


# ----------------------------------------------------------------------------------------------- locate

def ring_support(b, cx, cy, r):
    th = np.linspace(0, 2 * np.pi, 720, endpoint=False)
    ct, st = np.cos(th), np.sin(th)
    h, w = b.shape

    def cover(rad, tol):
        hit = np.zeros(th.shape, bool)
        for d in np.arange(-tol, tol + 0.5, 1.0):
            x = np.round(cx + (rad + d) * ct).astype(int)
            y = np.round(cy + (rad + d) * st).astype(int)
            ok = (x >= 0) & (x < w) & (y >= 0) & (y < h)
            hit[ok] |= b[y[ok], x[ok]]
        return hit.mean()

    return cover(r, 2), 0.5 * (cover(0.93 * r, 2) + cover(1.05 * r, 2))


def find_ring(score, manual=None, thr=None, name=None, verbose=False):
    """Locate and refine the stamp ring. Returns cx, cy, r (stroke centre), circ, thr, r_inner,
    sw (stroke width) and coverage in full-resolution px."""
    if manual is None:
        h, w = score.shape
        f = min(1.0, 1600.0 / max(h, w))
        small = score if f == 1 else cv2.resize(score, None, fx=f, fy=f, interpolation=cv2.INTER_AREA)
        # Threshold between paper noise (6 σ) and faint ink (¼ of the typical ink level); the Hough
        # image is the score blurred by ~a stroke width (dashed rings become continuous) and scaled
        # so that typical ink saturates.
        noise = 1.4826 * np.median(np.abs(small - np.median(small)))
        ink_level = float(np.percentile(small, 99.5))
        thr_s = max(6 * noise, 0.25 * ink_level)
        b = small > thr_s
        small = np.clip(cv2.GaussianBlur(small, (0, 0), 3.0) / (0.6 * ink_level) * 255, 0, 255).astype(np.uint8)
        minr = max(20, int(0.025 * min(h, w) * f))
        maxr = int(0.6 * min(small.shape))
        cands = cv2.HoughCircles(small, cv2.HOUGH_GRADIENT, dp=1.5, minDist=minr, param1=50, param2=15,
                                 minRadius=minr, maxRadius=maxr)
        circles = [] if cands is None else [tuple(c) for c in cands[0]]
        if not circles:  # fallback: large round contours
            contours, _ = cv2.findContours(b.astype(np.uint8), cv2.RETR_LIST, cv2.CHAIN_APPROX_NONE)
            for c in contours:
                if cv2.contourArea(c) >= 0.3 * math.pi * minr ** 2:
                    (ccx, ccy), cr = cv2.minEnclosingCircle(c)
                    circles.append((ccx, ccy, cr))
        best = None
        for cx, cy, r in circles:
            if not minr <= r <= maxr:
                continue
            sup, thin = ring_support(b, cx, cy, r)
            s = sup - thin
            if best is None or s > best["score"]:
                best = dict(score=s, cx=cx, cy=cy, r=r, support=sup, thin=thin)
        if best is None:
            raise SystemExit(f"{name}: no ring found; try --center X Y --radius R")
        if best["support"] < 0.5:
            print(f"warning [{name}]: weak ring support {best['support']:.2f} — check norm-{name}.png, "
                  "or pass --center X Y --radius R", file=sys.stderr)
        if verbose:
            print(f"[{name}] {len(circles)} circle candidates, ring support {best['support']:.2f}, "
                  f"ink just inside/outside {best['thin']:.2f}")
        cx, cy, r = best["cx"] / f, best["cy"] / f, best["r"] / f
    else:
        cx, cy, r = manual

    # Refine at full resolution: fit the circle through the midpoints of the ring's radial ink runs
    # (one point per angle, so text next to the ring cannot bias the fit), then once more through
    # the ring's own pixels within ±0.75 stroke widths of that circle.
    half = int(1.25 * r) + 8
    win, x0, y0 = window(score, cx, cy, half)
    v, u = np.mgrid[0:win.shape[0], 0:win.shape[1]].astype(np.float32)
    X0, Y0 = cx - x0, cy - y0   # ring centre in window coordinates (u, v)
    R = np.hypot(u - X0, v - Y0)
    if thr is None:
        thr = otsu(win[(R > 0.75 * r) & (R < 1.25 * r)])
    b = win > thr
    th = np.linspace(0, 2 * np.pi, ANGLES, endpoint=False)
    for _ in range(3):
        widths, inner, outer = radial_profile(b, X0, Y0, r, 0.15 * r, 0.06 * r)
        ok = (widths > 0) & (widths <= 2.5 * np.median(widths[widths > 0]))
        if ok.sum() < 12:
            break
        mid = (inner[ok] + outer[ok]) / 2
        X0, Y0, r = kasa(X0 + mid * np.cos(th[ok]), Y0 + mid * np.sin(th[ok]))
    sw = float(np.median(widths[ok])) if ok.any() else 4.0
    band = b & (np.abs(np.hypot(u - X0, v - Y0) - r) < 0.75 * sw + 1)
    X0, Y0, r = kasa(u[band], v[band])
    pts = np.column_stack([u[band], v[band]]).astype(np.float32)
    (_, (d1, d2), _) = cv2.fitEllipse(pts) if len(pts) >= 5 else ((0, 0), (1, 1), 0)
    r_inner = float(np.nanmedian(inner)) if np.isfinite(inner).any() else r - 1.5 * sw
    return dict(cx=x0 + X0, cy=y0 + Y0, r=r, circ=min(d1, d2) / max(d1, d2), thr=thr, r_inner=r_inner,
                sw=sw, coverage=float((widths > 0).mean()))


def estimate_rotation(score, ring, name=None, verbose=False):
    """Counter-clockwise angle (deg) that levels the date row: maximises the concentration
    (sum of squares) of the horizontal projection of the ink in the central rectangle
    |x − cx| < 0.45 r, |y − cy| < 0.30 r, where only the date row lives."""
    cx, cy, r = ring["cx"], ring["cy"], ring["r"]
    win, x0, y0 = window(score, cx, cy, int(1.05 * r) + 2)
    c = (float(cx - x0), float(cy - y0))
    v, u = np.mgrid[0:win.shape[0], 0:win.shape[1]].astype(np.float32)
    zone = (np.abs(u - c[0]) < 0.45 * ring["r_inner"]) & (np.abs(v - c[1]) < 0.30 * ring["r_inner"])

    def sharp(theta):
        M = cv2.getRotationMatrix2D(c, theta, 1.0)
        rot = cv2.warpAffine(win, M, (win.shape[1], win.shape[0]), flags=cv2.INTER_LINEAR,
                             borderMode=cv2.BORDER_REPLICATE)
        p = ((rot > ring["thr"]) & zone).sum(axis=1).astype(np.float64)
        return (p ** 2).sum() / (p.sum() ** 2)

    grid = np.arange(-45, 45.01, 1.5)
    t0 = grid[int(np.argmax([sharp(t) for t in grid]))]
    grid = np.arange(t0 - 1.5, t0 + 1.51, 0.25)
    best = grid[int(np.argmax([sharp(t) for t in grid]))]
    if verbose:
        print(f"[{name}] rotation estimate {best:+.2f}° (CCW)")
    return float(best)


def normalize(score, ring, angle, r_ours, thr=None):
    """Rotate about the ring centre, crop a square scaled so the ring's stroke-centre radius lands
    at r_ours·GRID, resample to N×N (INTER_AREA down / linear up). Returns the ink score on that
    grid (float32), the Otsu threshold of the crop, and native px per grid px."""
    scale = ring["r"] / (r_ours * GRID)
    S = N * scale
    win, x0, y0 = window(score, ring["cx"], ring["cy"], int(0.8 * S) + 2)
    c = (float(ring["cx"] - x0), float(ring["cy"] - y0))
    M = cv2.getRotationMatrix2D(c, angle, 1.0)
    rot = cv2.warpAffine(win, M, (win.shape[1], win.shape[0]), flags=cv2.INTER_LINEAR,
                         borderMode=cv2.BORDER_REPLICATE)
    sx, sy = int(round(c[0] - S / 2)), int(round(c[1] - S / 2))
    side = int(round(S))
    crop = rot[sy:sy + side, sx:sx + side]
    if thr is None:
        # Above Otsu when the paper just outside the ring is textured (kraft weave: 1.2× its 99th
        # percentile), but never above half the ring's own ink so faint text survives.
        v, u = np.mgrid[0:rot.shape[0], 0:rot.shape[1]].astype(np.float32)
        R = np.hypot(u - c[0], v - c[1])
        r_crop = r_ours * GRID * scale
        paper = rot[(R > 1.08 * r_crop) & (R < 1.3 * r_crop)]
        _, _, _, peak = radial_fwhm(rot, c[0], c[1], r_crop, 0.15 * r_crop, near=3 * scale)
        ink_ring = np.percentile(peak[peak > 0], 90) if (peak > 0).any() else 255
        thr = max(otsu(crop), min(1.2 * float(np.percentile(paper, 99)), 0.5 * float(ink_ring)))
    gray = cv2.resize(crop, (N, N), interpolation=cv2.INTER_AREA if side >= N else cv2.INTER_LINEAR)
    return gray, thr, scale


# ------------------------------------------------------------------------------------------------ metrics

def radial_fwhm(img, cx, cy, r, half_span, n=ANGLES, step=0.25, near=3 * GRID):
    """Sample img along the radius r ± half_span at n angles and take, per angle, the run around the
    peak (searched within ±`near` px of r, where the ring stroke centre lies) that stays above the
    baseline + half the peak height. Returns (width, inner, outer, peak) arrays; angles without a
    peak (rise ≤ 8/255) keep NaN."""
    rr = np.arange(-half_span, half_span + step / 2, step)
    widths, inner, outer, peak = np.zeros(n), np.full(n, np.nan), np.full(n, np.nan), np.zeros(n)
    for i, t in enumerate(np.linspace(0, 2 * np.pi, n, endpoint=False)):
        x = np.round(cx + (r + rr) * math.cos(t)).astype(int)
        y = np.round(cy + (r + rr) * math.sin(t)).astype(int)
        ok = (x >= 0) & (x < img.shape[1]) & (y >= 0) & (y < img.shape[0])
        rok, x, y = rr[ok], x[ok], y[ok]
        prof = img[y, x].astype(np.float64)
        base = np.percentile(prof, 10)
        win = np.flatnonzero(np.abs(rok) <= near)
        cand = win[prof[win] >= 0.9 * prof[win].max()]
        k = int(cand[np.argmin(np.abs(rok[cand]))])  # of the near-maximal samples, the one nearest r
        if prof[k] - base <= 8:
            continue
        half = base + 0.5 * (prof[k] - base)
        a = z = k
        while a > 0 and prof[a - 1] >= half:
            a -= 1
        while z < len(prof) - 1 and prof[z + 1] >= half:
            z += 1
        widths[i], inner[i], outer[i], peak[i] = (z - a + 1) * step, r + rok[a], r + rok[z], prof[k] - base
    return widths, inner, outer, peak


def drop_specks(mask):
    """Keep the substantial components (≥ 5 dot²: glyphs and their strokes) plus small ones
    touching their 1-dot neighbourhood ('.' separators, stroke fragments); isolated paper-texture
    blobs go."""
    n, lab, stats, _ = cv2.connectedComponentsWithStats(mask.astype(np.uint8), connectivity=8)
    if n <= 1:
        return mask
    good = np.zeros(n, bool)
    good[1:] = stats[1:, cv2.CC_STAT_AREA] >= 5 * GRID * GRID
    if not good.any():
        return mask
    k = 2 * GRID + 1
    near = cv2.dilate(good[lab].astype(np.uint8), np.ones((k, k), np.uint8)) > 0
    good[1:] |= (stats[1:, cv2.CC_STAT_AREA] >= GRID * GRID) & (np.bincount(lab[near], minlength=n)[1:] > 0)
    return good[lab]


def measure(gray, g, r_ours):
    """Metrics of an N×N ink score `gray` and its binary `g` whose ring stroke centre sits at
    r_ours dots from the middle. All lengths in dots, positions in % of the 192-dot square."""
    c = N / 2 - 0.5
    v, u = np.mgrid[0:N, 0:N].astype(np.float32)
    X, Y = u - c, v - c
    R = np.hypot(X, Y)
    rn = r_ours * GRID

    # Ring: FWHM of the radial ink profile at 72 angles (independent of the binary threshold).
    widths, inner, outer, peak = radial_fwhm(gray, c, c, rn, 12 * GRID)
    found = peak > 0
    ok = found & (peak >= 0.5 * np.median(peak[found])) if found.any() else found
    w = widths[ok] / GRID
    ring_px = g & (np.abs(R - rn) <= 2 * GRID)
    circ, offset = float("nan"), float("nan")
    if ring_px.sum() >= 5:
        (_, (d1, d2), _) = cv2.fitEllipse(np.column_stack([X[ring_px], Y[ring_px]]).astype(np.float32))
        circ = min(d1, d2) / max(d1, d2)
        ox, oy, _ = kasa(X[ring_px], Y[ring_px])  # ring centre vs the grid centre, px
        offset = math.hypot(ox, oy) / GRID
    m = dict(ring=dict(stroke=float(w.mean()) if ok.any() else float("nan"),
                       min=float(w.min()) if ok.any() else float("nan"),
                       max=float(w.max()) if ok.any() else float("nan"),
                       coverage=float(ok.mean() * 100), circ=circ, offset=offset,
                       inner=float(np.median(inner[ok]) / GRID) if ok.any() else r_ours - 1.5))

    # Ring removal per angle: smoothed inner edge minus half a dot.
    ie = inner.copy()
    ie[~ok] = np.nan
    med = np.nanmedian(ie) if np.isfinite(ie).any() else rn - 1.5 * GRID
    ie[~np.isfinite(ie)] = med
    ie = np.convolve(np.r_[ie[-2:], ie, ie[:2]], np.ones(5) / 5, mode="valid")
    phi = np.arctan2(Y, X)  # −π…π
    idx = np.round((phi + 2 * np.pi) / (2 * np.pi / ANGLES)).astype(int) % ANGLES
    disc = R < ie[idx] - 0.5 * GRID
    inner_mask = drop_specks(g & disc)

    # Date rows: the row range of the substantial components in the middle of the disc.
    n, lab, stats, cent = cv2.connectedComponentsWithStats(inner_mask.astype(np.uint8), connectivity=8)
    big = np.arange(1, n)[stats[1:, cv2.CC_STAT_AREA] >= 5 * GRID * GRID]
    central = big[(np.abs(cent[big, 0] - c) < 0.30 * N) & (np.abs(cent[big, 1] - c) < 0.12 * N)]
    date_rows = None
    if len(central):
        date_rows = (stats[central, cv2.CC_STAT_TOP].min() - GRID,
                     (stats[central, cv2.CC_STAT_TOP] + stats[central, cv2.CC_STAT_HEIGHT]).max() + GRID)
    band_of = np.zeros(n, int)
    for i in range(1, n):
        y0_, h_ = stats[i, cv2.CC_STAT_TOP], stats[i, cv2.CC_STAT_HEIGHT]
        if date_rows and min(y0_ + h_, date_rows[1]) - max(y0_, date_rows[0]) >= 0.5 * h_:
            band_of[i] = DATE
        else:
            band_of[i] = UPPER if cent[i][1] < c else LOWER
    band = band_of[lab]
    DT = cv2.distanceTransform(inner_mask.astype(np.uint8), cv2.DIST_L2, 5)
    deg = np.degrees(phi)  # 0 = right, −90 = top, +90 = bottom (image y down)

    for name, code, pole in (("upper", UPPER, -90), ("date", DATE, None), ("lower", LOWER, 90)):
        sel = band == code
        if not sel.any():
            m[name] = None
            continue
        pb = sel.sum(axis=1)
        ys = np.where(pb >= max(4, 0.02 * pb.max()))[0]
        xs = np.where(sel.any(axis=0))[0]
        rows = np.zeros(N, bool)
        rows[ys[0]:ys[-1] + 1] = True
        d = dict(cy=(ys[0] + ys[-1] + 1) / 2 / N * 100, h=(ys[-1] - ys[0] + 1) / N * 100,
                 width=(xs[-1] - xs[0] + 1) / N * 100,
                 stroke=(4 * float(DT[sel].mean()) - 2) / GRID,
                 ink=float(sel.sum() / (disc & rows[:, None]).sum() * 100))
        if pole is not None:
            a = (deg[sel] - pole + 180) % 360 - 180
            d["radius"] = float(R[sel].mean() / rn * 100)
            d["span"] = float(np.percentile(a, 98) - np.percentile(a, 2))
        m[name] = d
    m["ink_inside"] = float(inner_mask.sum() / disc.sum() * 100)
    m["gray"] = gray
    m["bands"] = band  # 0 none, UPPER/DATE/LOWER per grid pixel (for the bands-<name>.png debug output)
    # Horizontal projection of the inner ink, in dots (for plots / debugging).
    m["profile"] = inner_mask.reshape(SIZE, GRID, SIZE, GRID).sum(axis=(1, 3)).astype(int).tolist()
    return m


def xor_metrics(ours, ref, r_inner_dots):
    """Inside-ring XOR % of two 192×192 masks, best over ±2 px shifts of `ref`."""
    c = SIZE / 2 - 0.5
    v, u = np.mgrid[0:SIZE, 0:SIZE]
    inside = np.hypot(u - c, v - c) < r_inner_dots
    best = None
    for dy in range(-2, 3):
        for dx in range(-2, 3):
            sh = np.zeros_like(ref)
            sh[max(0, dy):SIZE + min(0, dy), max(0, dx):SIZE + min(0, dx)] = \
                ref[max(0, -dy):SIZE + min(0, -dy), max(0, -dx):SIZE + min(0, -dx)]
            mm = float(((sh ^ ours) & inside).sum() / inside.sum() * 100)
            if best is None or mm < best[0]:
                best = (mm, dx, dy, sh)
    return dict(xor=best[0], dx=best[1], dy=best[2], shifted=best[3])


# ------------------------------------------------------------------------------------------------ outputs

def save_rgb(path, rgb):
    Image.fromarray(rgb).resize((SIZE * OUT_SCALE,) * 2, Image.NEAREST).save(path)


def overlay_rgb(ours, ref):
    rgb = np.full((SIZE, SIZE, 3), 255, np.uint8)
    rgb[ref & ~ours] = (220, 50, 50)    # reference only → red
    rgb[ours & ~ref] = (50, 80, 220)    # ours only → blue
    rgb[ours & ref] = (30, 30, 30)      # both → dark
    return rgb


def xor_rgb(ours, ref):
    rgb = np.full((SIZE, SIZE, 3), 255, np.uint8)
    rgb[ours | ref] = (185, 185, 185)
    rgb[ours ^ ref] = (0, 0, 0)
    return rgb


def bands_rgb(m):
    """Band assignment at 768 (upper arc blue, date green, lower arc red) over the grey score."""
    rgb = np.clip(255 - m["gray"], 0, 255).astype(np.uint8)
    rgb = np.stack([rgb] * 3, axis=-1)
    for code, colour in ((UPPER, (40, 60, 230)), (DATE, (0, 150, 0)), (LOWER, (220, 30, 30))):
        rgb[m["bands"] == code] = colour
    return cv2.resize(rgb, (SIZE, SIZE), interpolation=cv2.INTER_AREA)


def mono_rgb(mask):
    rgb = np.full((SIZE, SIZE, 3), 255, np.uint8)
    rgb[mask] = (0, 0, 0)
    return rgb


def write_summary(path, ours, rows):
    tiles = [mono_rgb(ours)]
    for r in rows:
        tiles += [mono_rgb(r["norm"]), overlay_rgb(ours, r["shifted"]), xor_rgb(ours, r["shifted"])]
    k = SIZE * OUT_SCALE // 2
    cols = 3
    sheet = Image.new("RGB", (cols * k, math.ceil(len(tiles) / cols) * k), "white")
    for i, t in enumerate(tiles):
        sheet.paste(Image.fromarray(t).resize((k, k), Image.NEAREST), ((i % cols) * k, (i // cols) * k))
    sheet.save(path)


# -------------------------------------------------------------------------------------------------- main

def fmt(v, nd=1, suffix=""):
    return "—" if v is None or (isinstance(v, float) and not math.isfinite(v)) else f"{v:.{nd}f}{suffix}"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("ours", help="our 192×192 1-bit stamp (e.g. /tmp/pm-ours.png)")
    ap.add_argument("refs", nargs="+", help="photos/scans of real stamps")
    ap.add_argument("--rotate-deg", type=float, help="rotate every reference CCW by this angle instead of estimating")
    ap.add_argument("--no-auto-rotate", action="store_true", help="do not estimate the rotation (use 0°)")
    ap.add_argument("--center", type=float, nargs=2, metavar=("X", "Y"), help="ring centre in full-res px (single ref)")
    ap.add_argument("--radius", type=float, help="ring stroke-centre radius in px (single ref)")
    ap.add_argument("--thr", type=float, help="binarisation threshold on the ink score (0–255) instead of the automatic one")
    ap.add_argument("--channel", choices=["auto", "min", "lum"], default="auto", help="ink-score channel")
    ap.add_argument("--out", default="build/postmark-compare", help="output directory")
    ap.add_argument("--json", action="store_true", help="also print the metrics as JSON")
    ap.add_argument("-v", "--verbose", action="store_true", help="per-reference detection details")
    args = ap.parse_args()

    arr = np.asarray(ImageOps.exif_transpose(Image.open(args.ours)).convert("L"))
    if arr.shape != (SIZE, SIZE):
        raise SystemExit(f"{args.ours}: expected {SIZE}×{SIZE}, got {arr.shape[1]}×{arr.shape[0]}")
    ours = arr < 128
    v, u = np.mgrid[0:SIZE, 0:SIZE]
    R192 = np.hypot(u - SIZE / 2 + 0.5, v - SIZE / 2 + 0.5)
    r_ours = float(R192[ours & (R192 > 0.9 * SIZE / 2)].mean())
    ours_g = np.repeat(np.repeat(ours, GRID, 0), GRID, 1)
    m_ours = measure(ours_g.astype(np.float32) * 255, ours_g, r_ours)
    r_inner_ours = m_ours["ring"]["inner"]
    os.makedirs(args.out, exist_ok=True)

    def serialisable(m):
        return {k: val for k, val in m.items() if k not in ("profile", "gray", "bands")}

    rows, metrics = [], {"ours": serialisable(m_ours)}
    metrics["ours"]["ring_radius_dots"] = r_ours
    for path in args.refs:
        name = os.path.splitext(os.path.basename(path))[0]
        score = load_score(path, args.channel)
        ring = find_ring(score, (args.center + [args.radius]) if args.center and args.radius else None,
                         args.thr, name, args.verbose)
        angle = 0.0 if args.no_auto_rotate else (args.rotate_deg if args.rotate_deg is not None
                                                 else estimate_rotation(score, ring, name, args.verbose))
        gray, thr_used, scale = normalize(score, ring, angle, r_ours, args.thr)
        g = gray > thr_used
        norm = cv2.resize(g.astype(np.float32), (SIZE, SIZE), interpolation=cv2.INTER_AREA) >= 0.5
        m = measure(gray, g, r_ours)
        m["ring"]["circ"] = ring["circ"]  # native-resolution fit beats the 768 grid
        x = xor_metrics(ours, norm, r_inner_ours - 0.5)
        m["xor"] = x["xor"]
        m.update(shift=[x["dx"], x["dy"]], rotation=angle, ring_px=2 * ring["r"], px_per_dot=scale * GRID,
                 thr=thr_used, file=path)
        metrics[name] = serialisable(m)
        save_rgb(os.path.join(args.out, f"overlay-{name}.png"), overlay_rgb(ours, x["shifted"]))
        save_rgb(os.path.join(args.out, f"xor-{name}.png"), xor_rgb(ours, x["shifted"]))
        save_rgb(os.path.join(args.out, f"norm-{name}.png"), mono_rgb(norm))
        save_rgb(os.path.join(args.out, f"bands-{name}.png"), bands_rgb(m))
        rows.append(dict(name=name, m=m, norm=norm, shifted=x["shifted"]))
        if args.verbose:
            print(f"[{name}] ring Ø {2 * ring['r']:.0f} px ({scale * GRID:.2f} px/dot), circularity "
                  f"{ring['circ']:.3f}, rotation {angle:+.2f}°, thr {thr_used:.0f}, "
                  f"ring centre {m['ring']['offset']:.2f} dots off grid centre")

    write_summary(os.path.join(args.out, "summary.png"), ours, rows)
    with open(os.path.join(args.out, "metrics.json"), "w") as f:
        json.dump(metrics, f, indent=1, ensure_ascii=False)

    # Markdown table: one column per image, mean±std over the references.
    def band(m, key, item):
        b = m.get(key)
        return b.get(item) if b else None

    def ring_stroke(m):
        r = m["ring"]
        return f"{r['stroke']:.2f} [{r['min']:.1f}–{r['max']:.1f}]" if math.isfinite(r["stroke"]) else "—"

    spec = [  # (label, getter, decimals)
        ("ring stroke width (FWHM), dots [min–max]", ring_stroke, None),
        ("ring circularity (min/maj axis)", lambda m: m["ring"]["circ"], 3),
        ("upper arc: centre y, % Ø", lambda m: band(m, "upper", "cy"), 1),
        ("upper arc: height, % Ø", lambda m: band(m, "upper", "h"), 1),
        ("upper arc: text radius, % r", lambda m: band(m, "upper", "radius"), 1),
        ("upper arc: span, °", lambda m: band(m, "upper", "span"), 0),
        ("upper arc: stroke, dots", lambda m: band(m, "upper", "stroke"), 2),
        ("upper arc: ink, % of band area", lambda m: band(m, "upper", "ink"), 1),
        ("date row: centre y, % Ø", lambda m: band(m, "date", "cy"), 1),
        ("date row: height, % Ø", lambda m: band(m, "date", "h"), 1),
        ("date row: width, % Ø", lambda m: band(m, "date", "width"), 1),
        ("date row: stroke, dots", lambda m: band(m, "date", "stroke"), 2),
        ("date row: ink, % of band area", lambda m: band(m, "date", "ink"), 1),
        ("lower row: centre y, % Ø", lambda m: band(m, "lower", "cy"), 1),
        ("lower row: height, % Ø", lambda m: band(m, "lower", "h"), 1),
        ("lower row: text radius, % r", lambda m: band(m, "lower", "radius"), 1),
        ("lower row: span, °", lambda m: band(m, "lower", "span"), 0),
        ("lower row: stroke, dots", lambda m: band(m, "lower", "stroke"), 2),
        ("lower row: ink, % of band area", lambda m: band(m, "lower", "ink"), 1),
        ("ink inside ring, % of disc", lambda m: m["ink_inside"], 1),
        ("XOR inside ring, best ±2 px shift, %", lambda m: m.get("xor"), 2),
        ("best shift (dx, dy), px", None, None),
    ]
    cols = [("ours", m_ours)] + [(r["name"], r["m"]) for r in rows]
    ref_ms = [m for _, m in cols[1:]]

    def mean_std(getter, nd=2):
        vals = np.array([v for v in (getter(m) for m in ref_ms) if v is not None and math.isfinite(v)], float)
        return f"{vals.mean():.{nd}f}±{vals.std():.{nd}f}" if len(vals) else "—"

    lines = ["| metric | " + " | ".join(n for n, _ in cols) + " | refs mean±std |",
             "|---|" + "---|" * (len(cols) + 1)]
    for label, getter, nd in spec:
        if getter is None:
            cells = ["—"] + [f"({m['shift'][0]:+d}, {m['shift'][1]:+d})" for m in ref_ms]
            std = ""
        elif nd is None:
            cells = [getter(m) for _, m in cols]
            vals = np.array([m["ring"]["stroke"] for m in ref_ms if math.isfinite(m["ring"]["stroke"])])
            std = f"{vals.mean():.2f}±{vals.std():.2f}" if len(vals) else "—"
        else:
            cells = [fmt(getter(m), nd) for _, m in cols]
            std = mean_std(getter, 2 if nd == 2 else 1)
        lines.append(f"| {label} | " + " | ".join(cells) + f" | {std} |")
    table = "\n".join(lines)
    print(table)
    if args.json:
        print(json.dumps(metrics, ensure_ascii=False))
    with open(os.path.join(args.out, "table.md"), "w") as f:
        f.write(table + "\n")


if __name__ == "__main__":
    main()
