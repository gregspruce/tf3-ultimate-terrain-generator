#!/usr/bin/env python3
"""
utg_run.py - run the UTG terrain core (mod/content/scripts/.../core) outside the game.

Runs the same Lua 5.2 code the Studio window runs (pipeline.run), then writes:
  <name>_shade.png    hillshade with height tint (sea, lowland, rock, snow), downscaled for viewing
  <name>_height.png   16-bit grayscale heightmap at full resolution (4 m), usable in Gaea / World Machine
  <name>_report.txt   the UTG report (same text as the Report tab) plus stage timings
  <name>.json         the settings that were used

Needs: Python 3, pip install lupa numpy pillow

Usage:
  python tools/utg_run.py tools/cases/alpine_ref.json
  python tools/utg_run.py tools/cases/alpine_ref.json --size 8192 --name quick   (smaller map, faster)
  python tools/utg_run.py tools/cases/alpine_ref.json --set tune.gullies=0       (override one value)
"""

import argparse
import json
import os
import sys
import time

import numpy as np
from PIL import Image
from lupa import lua52
try:
    from lupa import luajit21
except ImportError:  # LuaJIT is optional: --lua52 is always there
    luajit21 = None

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CONTENT = os.path.join(ROOT, "mod", "content")
PREFIX = "ultimate_terrain_generator::/"

# 16-bit export: height = value / H_SCALE - H_OFFSET (1/16 m steps, -1000 .. 3095 m)
H_OFFSET, H_SCALE = 1000.0, 16.0

LUA_HOST = r"""
local content, prefix, hscale, hoffset = ...
local cache = {}
local plain_require = require
function require(name)
    if cache[name] ~= nil then return cache[name] end
    local rel = name:sub(1, #prefix) == prefix and name:sub(#prefix + 1) or nil
    if not rel then return plain_require(name) end
    local chunk, err = loadfile(content .. "/" .. rel)
    if not chunk then error(err) end
    local m = chunk(name)
    if m == nil then m = true end
    cache[name] = m
    return m
end

local host = {}

function host.run(settings, sizeX, sizeY, onStage)
    local pipeline = require(prefix .. "scripts/ultimate_terrain_generator/core/pipeline.lua")
    return pipeline.run(settings, { sizeX = sizeX, sizeY = sizeY }, { stage = onStage })
end

function host.reportText(result)
    local report = require(prefix .. "scripts/ultimate_terrain_generator/core/report.lua")
    local ok, lines = pcall(report.format, result.report)
    if not ok then return "report.format failed: " .. tostring(lines) end
    if type(lines) == "table" then return table.concat(lines, "\n") end
    return tostring(lines)
end

-- heights -> binary file of big-endian uint16, row by row (Lua 5.2 has no string.pack)
function host.writeHeights(result, path)
    local H, w, h = result.heights, result.w, result.h
    local f = assert(io.open(path, "wb"))
    local floor, char, unpack = math.floor, string.char, (table.unpack or unpack)
    local CH = 2000
    local buf = {}
    for j = 0, h - 1 do
        local base = j * w
        local i = 0
        while i < w do
            local n = math.min(CH, w - i)
            for k = 1, n do
                local v = floor((H[base + i + k] + hoffset) * hscale + 0.5)
                if v < 0 then v = 0 elseif v > 65535 then v = 65535 end
                buf[2 * k - 1] = floor(v / 256)
                buf[2 * k] = v % 256
            end
            f:write(char(unpack(buf, 1, 2 * n)))
            i = i + n
        end
    end
    f:close()
    return w, h
end

return host
"""


def to_lua(lua, value):
    """Python dict/list/scalars -> Lua table (recursively)."""
    if isinstance(value, dict):
        t = lua.table()
        for k, v in value.items():
            t[k] = to_lua(lua, v)
        return t
    if isinstance(value, list):
        t = lua.table()
        for i, v in enumerate(value, 1):
            t[i] = to_lua(lua, v)
        return t
    return value


def apply_override(cfg, expr):
    key, _, raw = expr.partition("=")
    try:
        val = json.loads(raw)
    except json.JSONDecodeError:
        val = raw
    node = cfg
    parts = key.split(".")
    for p in parts[:-1]:
        node = node.setdefault(p, {})
    node[parts[-1]] = val


def shade(H, cell=4.0, snow=330.0):
    """Hillshade (light from north-west) times a simple height tint, as an RGB uint8 array."""
    gy, gx = np.gradient(H, cell)
    az, alt = np.radians(315.0), np.radians(40.0)
    slope = np.arctan(np.hypot(gx, gy))
    aspect = np.arctan2(-gx, gy)
    hs = np.sin(alt) * np.cos(slope) + np.cos(alt) * np.sin(slope) * np.cos(az - aspect)
    hs = np.clip(hs, 0, 1)

    tint = np.empty(H.shape + (3,), np.float32)
    land_lo = np.array([0.42, 0.62, 0.35])   # lowland green
    land_hi = np.array([0.55, 0.47, 0.36])   # upland brown
    rock = np.array([0.62, 0.60, 0.58])      # steep ground
    snowc = np.array([0.97, 0.97, 1.00])
    t = np.clip(H / snow, 0, 1)[..., None]
    tint[:] = land_lo * (1 - t) + land_hi * t
    steep = np.clip((np.hypot(gx, gy) - 0.45) / 0.35, 0, 1)[..., None]
    tint = tint * (1 - steep) + rock * steep
    tint = np.where((H >= snow)[..., None], snowc, tint)
    rgb = tint * (0.35 + 0.65 * hs[..., None])
    water = H < 0
    rgb[water] = np.array([0.20, 0.45, 0.75]) * (0.8 + 0.2 * np.clip(1 + H[water] / 30, 0, 1))[..., None]
    return (np.clip(rgb, 0, 1) * 255).astype(np.uint8)


def save_crop(rgb, h, spec, path, cell=4.0, min_px=1024):
    """Crop X,Y,W,H of the north-up shaded image, in metres: (X, Y) is the rectangle's south-west corner, measured
    from the map's south-west corner (X east, Y north, as in the game); W, H its width and height. Parts outside the
    map are cut off."""
    try:
        x0, y0, cw, ch = (float(t) for t in spec.split(","))
    except ValueError:
        raise SystemExit(f"--crop {spec}: expected four numbers X,Y,W,H (metres)")
    if cw <= 0 or ch <= 0:
        raise SystemExit(f"--crop {spec}: W and H must be greater than 0")
    W = rgb.shape[1]
    c0, c1 = max(0, int(round(x0 / cell))), min(W, int(round((x0 + cw) / cell)))
    # image rows count from the north edge: the rectangle's north edge is the top row
    r0, r1 = max(0, (h - 1) - int(round((y0 + ch) / cell))), min(h, (h - 1) - int(round(y0 / cell)))
    if c1 <= c0 or r1 <= r0:
        raise SystemExit(f"--crop {spec}: outside the map ({W * cell:.0f} x {h * cell:.0f} m)")
    crop = rgb[r0:r1, c0:c1]
    img = Image.fromarray(crop)
    if max(img.size) < min_px:  # small crops: enlarge (whole factor, sharp pixels) so 4 m texels stay visible
        k = -(-min_px // max(img.size))
        img = img.resize((img.width * k, img.height * k), Image.NEAREST)
    img.save(path)
    print(f"  crop {spec} m -> {os.path.basename(path)} ({crop.shape[1]} x {crop.shape[0]} nodes)")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("case", help="JSON file with settings (see tools/cases/)")
    ap.add_argument("--size", type=float, help="map size in metres (square), overrides the case")
    ap.add_argument("--name", help="output name (default: case file name)")
    ap.add_argument("--out", default=os.path.join(ROOT, "tools", "out"), help="output folder")
    ap.add_argument("--set", action="append", default=[], metavar="KEY=VALUE",
                    help="override a setting, e.g. --set relief=4 --set tune.gullies=1.5")
    ap.add_argument("--view", type=int, default=2048, help="width of the shaded PNG in pixels (0 = full size)")
    ap.add_argument("--no-height", action="store_true", help="skip the 16-bit heightmap PNG")
    ap.add_argument("--report-only", action="store_true", help="no images: report and timings only (fast final check)")
    ap.add_argument("--lua52", action="store_true",
                    help="run on Lua 5.2 as the game does (slow); default LuaJIT, about 7 x faster, same heights")
    ap.add_argument("--crop", action="append", default=[], metavar="X,Y,W,H",
                    help="also write <name>_crop[_N].png at full 4 m resolution: a W x H metre rectangle whose "
                         "south-west corner is (X, Y) metres from the map's south-west corner (repeatable)")
    args = ap.parse_args()

    with open(args.case, encoding="utf-8") as f:
        case = json.load(f)
    if args.size:
        case["sizeX"] = case["sizeY"] = args.size
    settings = case.setdefault("settings", {})
    for expr in args.set:  # sizeX / sizeY go to the case, everything else into settings
        apply_override(case if expr.startswith("size") else settings, expr)
    sizeX, sizeY = float(case.get("sizeX", 11264)), float(case.get("sizeY", case.get("sizeX", 11264)))
    name = args.name or os.path.splitext(os.path.basename(args.case))[0]
    os.makedirs(args.out, exist_ok=True)
    base = os.path.join(args.out, name)

    runtime = lua52 if (args.lua52 or luajit21 is None) else luajit21
    lua = runtime.LuaRuntime(unpack_returned_tuples=True)
    host = lua.execute(LUA_HOST, CONTENT.replace("\\", "/"), PREFIX, H_SCALE, H_OFFSET)

    t0 = time.time()
    last = [t0]

    def on_stage(stage):
        now = time.time()
        print(f"  {stage:<10} {now - last[0]:6.1f} s", flush=True)
        last[0] = now

    print(f"{name}: {sizeX / 1000:.1f} x {sizeY / 1000:.1f} km, settings {json.dumps(settings)}", flush=True)
    result = host.run(to_lua(lua, settings), sizeX, sizeY, on_stage)
    t_run = time.time() - t0

    raw = base + ".u16"
    w, h = host.writeHeights(result, raw)
    report = host.reportText(result)
    c = result.coarse
    if c is not None and c.K is not None:  # rock hardness (geology.lua), coarse grid, north up
        gw, gh = int(c.g.w), int(c.g.h)
        np.save(base + "_K.npy", np.flipud(np.array([c.K[k] for k in range(1, gw * gh + 1)]).reshape(gh, gw)))
    del result
    lua.execute("collectgarbage()")

    # the core's row j = 0 is the south edge (y grows northwards); images have row 0 at the top, so flip to put
    # north up, as the Studio preview shows it (checked against the game, 2026-11-30)
    U = np.flipud(np.fromfile(raw, dtype=">u2").reshape(h, w))
    os.remove(raw)
    H = U.astype(np.float32) / H_SCALE - H_OFFSET
    if not args.no_height:
        Image.fromarray(U.astype(np.uint16)).save(base + "_height.png")

    if args.report_only:
        with open(base + "_report.txt", "w", encoding="utf-8") as f:
            f.write(f"{name}: {sizeX / 1000:.2f} x {sizeY / 1000:.2f} km, {w} x {h} nodes\n")
            f.write(f"settings: {json.dumps(settings)}\n")
            f.write(f"pipeline: {t_run:.1f} s\n\n")
            f.write(report + "\n")
        print(report)
        return
    rgb = shade(H)
    for n, spec in enumerate(args.crop):
        save_crop(rgb, h, spec, base + ("_crop.png" if len(args.crop) == 1 else f"_crop_{n + 1}.png"))
    img = Image.fromarray(rgb)
    if args.view and w > args.view:
        img = img.resize((args.view, round(args.view * h / w)), Image.LANCZOS)
    img.save(base + "_shade.png")

    with open(base + "_report.txt", "w", encoding="utf-8") as f:
        f.write(f"{name}: {sizeX / 1000:.2f} x {sizeY / 1000:.2f} km, {w} x {h} nodes\n")
        f.write(f"settings: {json.dumps(settings)}\n")
        f.write(f"pipeline: {t_run:.1f} s\n")
        f.write(f"height: min {H.min():.1f} m, max {H.max():.1f} m\n")
        f.write(f"height png: value / {H_SCALE:g} - {H_OFFSET:g} = metres\n\n")
        f.write(report + "\n")
    with open(base + ".json", "w", encoding="utf-8") as f:
        json.dump({"sizeX": sizeX, "sizeY": sizeY, "settings": settings}, f, indent=2)
    print(f"done in {time.time() - t0:.1f} s -> {base}_shade.png")


if __name__ == "__main__":
    sys.exit(main())
