#!/usr/bin/env python3
"""
detail_metrics.py - measure the surface-detail texture (detail.lua) of one case.

Runs the case twice (Surface detail on / off, Erosion off in both), takes the difference = the detail texture
alone, and reports:
  rms          height of the detail (m)
  rep1024      autocorrelation at a 1024 m shift (the old 256-texel tile period); 1 = identical, 0 = unrelated
  grid16       how much the 16 m axis-aligned "hairline" grid stands out in the spectrum (1 = no peak)
and writes <name>_detail.png (shaded detail of the busiest 4 km window).

Usage: python tools/detail_metrics.py tools/cases/passes_default.json [--size 8192] [--name x]
"""
import argparse
import os
import subprocess
import sys

import numpy as np
from PIL import Image

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "tools", "out")


def run(case, size, name, detail):
    cmd = [sys.executable, os.path.join(ROOT, "tools", "utg_run.py"), case, "--size", str(size), "--name", name,
           "--view", "256", "--set", "tune.gullies=0", "--set", f"tune.detail={detail}"]
    out = subprocess.run(cmd, capture_output=True, text=True, check=True).stdout
    secs = [l for l in out.splitlines() if l.strip().startswith("detail")]
    H = np.array(Image.open(os.path.join(OUT, name + "_height.png"))).astype(np.float64) / 16 - 1000
    return H, secs[0].split()[-2] if secs else "?"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("case")
    ap.add_argument("--size", type=float, default=8192)
    ap.add_argument("--name", default="dm")
    a = ap.parse_args()
    H1, t1 = run(a.case, a.size, a.name + "_on", 1)
    H0, t0 = run(a.case, a.size, a.name + "_off", 0)
    d = H1 - H0
    S = 1024
    best = (0, 0, 0)
    for y in range(0, d.shape[0] - S, 128):
        for x in range(0, d.shape[1] - S, 128):
            v = (np.abs(d[y:y + S, x:x + S]) > 0.1).mean()
            if v > best[0]:
                best = (v, x, y)
    _, x0, y0 = best
    c = d[y0:y0 + S, x0:x0 + S]
    c = c - c.mean()
    f = np.fft.fft2(c)
    ac = np.fft.ifft2(f * np.conj(f)).real
    ac /= ac[0, 0]
    rep = (ac[0, 256] + ac[256, 0]) / 2
    # spectrum along the axes: power at period 4 texels (16 m) against its neighbours
    p = np.abs(f) ** 2
    k = S // 4
    axis = (p[0, k - 2:k + 3] + p[k - 2:k + 3, 0])
    grid = axis[2] / max(1e-9, np.median(np.r_[axis[:2], axis[3:]]))
    gy, gx = np.gradient(c, 4.0)
    img = np.clip(0.5 + (gx - gy) * 1.2, 0, 1)
    Image.fromarray((img * 255).astype(np.uint8)).save(os.path.join(OUT, a.name + "_detail.png"))
    print(f"{a.name}: rms {d[np.abs(d) > 0.1].std():.2f} m, rep1024 {rep:.3f}, grid16 {grid:.1f}, "
          f"detail stage {t1} s (off: {t0} s)")


if __name__ == "__main__":
    main()
