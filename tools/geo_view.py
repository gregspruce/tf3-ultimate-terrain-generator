"""Side-by-side hillshades of finished runs, optionally with the rock hardness map of one of them.

  python tools/geo_view.py out.png geo0 geo15 geo20                 whole map, one panel per run
  python tools/geo_view.py out.png geo0 geo15 --k geo15             plus the hardness map of geo15 (needs geo15_K.npy)
  python tools/geo_view.py out.png geo0 geo15 --region 9000,9000,8000,8000   close-up X,Y,W,H in metres (as --crop)

Runs are names from utg_run.py (--name) in tools/out; their <name>_height.png is read.
"""
import argparse, os
import numpy as np
from PIL import Image, ImageDraw

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "out")


def load(name):
    return np.array(Image.open(os.path.join(OUT, name + "_height.png"))).astype(np.float64) / 16 - 1000


def shade(h, cell):
    gy, gx = np.gradient(h, cell)
    return np.clip((gx * 0.6 + gy * 0.6 + 1) / np.sqrt(gx * gx + gy * gy + 1), 0, 1.3) / 1.3


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("out")
    ap.add_argument("runs", nargs="+")
    ap.add_argument("--k", help="run whose hardness map (<name>_K.npy) is shown as an extra panel")
    ap.add_argument("--region", help="X,Y,W,H in metres (south-west corner, width, height)")
    ap.add_argument("--px", type=int, default=700, help="panel size in pixels")
    a = ap.parse_args()

    panels = []
    for name in a.runs + ([a.k] if a.k else []):
        h = load(name)
        H = h.shape[0]
        x0, y0, x1, y1 = 0, 0, h.shape[1], H
        if a.region:
            x, y, w, hh = (float(v) for v in a.region.split(","))
            x0, x1 = int(x / 4), int((x + w) / 4)
            y0, y1 = (H - 1) - int((y + hh) / 4), (H - 1) - int(y / 4)
        c = h[y0:y1, x0:x1]
        step = max(1, min(c.shape) // (2 * a.px))  # whole map: 16 m is plenty for a panel
        s = shade(c[::step, ::step], 4.0 * step)
        if name == a.k and len(panels) == len(a.runs):
            K = np.load(os.path.join(OUT, name + "_K.npy"))
            ky = (np.arange(c.shape[0])[::step] + y0) * K.shape[0] // H
            kx = (np.arange(c.shape[1])[::step] + x0) * K.shape[1] // h.shape[1]
            k = np.clip(K[np.ix_(ky, kx)], 0, 1)[: s.shape[0], : s.shape[1]]
            soft, hard = np.array([0.15, 0.6, 0.25]), np.array([0.8, 0.2, 0.15])
            mid = np.array([0.95, 0.85, 0.45])
            col = np.where(k[..., None] < 0.5, soft + (mid - soft) * (k[..., None] * 2), mid + (hard - mid) * (k[..., None] * 2 - 1))
            rgb = col * (0.35 + 0.65 * s[..., None])
            rgb[c[::step, ::step] <= 0.5] = [0.55, 0.68, 0.80]
            img, label = Image.fromarray((rgb * 255).astype(np.uint8)), name + ": Haerte (gruen weich, rot hart)"
        else:
            img, label = Image.fromarray((s * 255).astype(np.uint8)).convert("RGB"), name
        r = a.px / max(img.size)
        panels.append((img.resize((round(img.width * r), round(img.height * r)), Image.LANCZOS), label))

    W = sum(p.width for p, _ in panels) + 10 * (len(panels) - 1)
    Hh = max(p.height for p, _ in panels) + 30
    sheet = Image.new("RGB", (W, Hh), "white")
    d, x = ImageDraw.Draw(sheet), 0
    for p, label in panels:
        sheet.paste(p, (x, 30))
        d.text((x + 8, 8), label, fill="black")
        x += p.width + 10
    sheet.save(a.out)
    print("wrote", a.out)


if __name__ == "__main__":
    main()
