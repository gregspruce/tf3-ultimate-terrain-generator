#!/usr/bin/env python3
"""
compare.py - put two or more images side by side with a caption over each (e.g. before / after crops).

Usage: python tools/compare.py out.png first.png:"caption" second.png:"caption" ...
  (the caption is optional; without it the file name is shown)
"""
import sys

from PIL import Image, ImageDraw


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    items = []
    for arg in sys.argv[2:]:
        # the caption follows the last ":", unless that ":" belongs to a Windows drive letter (D:\...)
        path, sep, label = arg.rpartition(":")
        if not sep or len(path) == 1 or "\\" in label or "/" in label:
            path, label = arg, ""
        items.append((Image.open(path).convert("RGB"), label or path))
    h = max(im.height for im, _ in items)
    gap, top = 16, 28
    out = Image.new("RGB", (sum(im.width for im, _ in items) + gap * (len(items) - 1), h + top), (255, 255, 255))
    draw = ImageDraw.Draw(out)
    x = 0
    for im, label in items:
        out.paste(im, (x, top))
        draw.text((x + 4, 6), label, fill=(0, 0, 0))
        x += im.width + gap
    out.save(sys.argv[1])


if __name__ == "__main__":
    main()
