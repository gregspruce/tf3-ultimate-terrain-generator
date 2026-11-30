#!/usr/bin/env python3
"""
gully_metrics.py - how regular the erosion stripes (gullies.lua) are, in given regions.

Runs the case with Erosion 100 % and 0 %; the difference is the stripe layer alone. Per region (X,Y,W,H metres,
as --crop) it prints:
  rms     depth of the stripes (m)
  peak    power of the strongest wavelength / median power over 60 m .. min(1000 m, half the region's short side): a regular comb gives a tall peak
  at      that wavelength (m)
Usage: python tools/gully_metrics.py case.json --name x --region 13812,2532,2544,1404 [--region ...] [--set k=v]
"""
import argparse, os, subprocess, sys
import numpy as np
from PIL import Image

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "tools", "out")


def heights(case, name, sets):
    cmd = [sys.executable, os.path.join(ROOT, "tools", "utg_run.py"), case, "--name", name, "--view", "256"]
    for s in sets:
        cmd += ["--set", s]
    log = subprocess.run(cmd, capture_output=True, text=True, check=True).stdout
    t = next((l.split()[1] for l in log.splitlines() if l.strip().startswith("detail")), "?")
    return np.array(Image.open(os.path.join(OUT, name + "_height.png"))).astype(np.float64) / 16 - 1000, t


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("case")
    ap.add_argument("--name", default="gm")
    ap.add_argument("--region", action="append", required=True)
    ap.add_argument("--set", action="append", default=[])
    a = ap.parse_args()
    h1, t1 = heights(a.case, a.name + "_on", a.set)
    h0, _ = heights(a.case, a.name + "_off", a.set + ["tune.gullies=0"])
    g, n = h1 - h0, h1.shape[0]
    print(f"{a.name}: detail stage {t1} s")
    for r in a.region:
        x, y, w, h = (float(v) / 4 for v in r.split(","))
        c = g[int(n - 1 - y - h):int(n - 1 - y), int(x):int(x + w)]
        c = (c - c.mean()) * np.outer(np.hanning(c.shape[0]), np.hanning(c.shape[1]))
        p = np.abs(np.fft.fft2(c)) ** 2
        fy, fx = np.meshgrid(np.fft.fftfreq(c.shape[0], 4.0), np.fft.fftfreq(c.shape[1], 4.0), indexing="ij")
        wl = 1 / np.maximum(np.hypot(fx, fy), 1e-9)
        bins = np.geomspace(60, min(1000, 2 * min(c.shape)), 20)  # up to half the region's short side
        spec = np.array([p[(wl >= lo) & (wl < hi)].mean() for lo, hi in zip(bins[:-1], bins[1:])])
        k = spec.argmax()
        print(f"  {r}: rms {g[int(n - 1 - y - h):int(n - 1 - y), int(x):int(x + w)].std():.2f} m, "
              f"peak {spec[k] / np.median(spec):.1f} at {np.sqrt(bins[k] * bins[k + 1]):.0f} m")


if __name__ == "__main__":
    main()
