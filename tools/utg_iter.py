"""Fast iteration on the detail stage: the pipeline runs once up to the detail stage (cached in this session), then
every variant recomputes only the detail stage (and the scree) inside a window, and the variants are put side by side.

  python tools/utg_iter.py tools/cases/passes_default.json --set tune.geology=1.5 \\
      --window 14500,8500,2000,2000 \\
      --var "" --var "detail.WALL_H = 150" --var "detail.WALL_H = 250; detail.WALL_EDGE = 0.015" \\
      --out /tmp/iter.png

  --window X,Y,W,H  metres from the south-west corner (as --crop); about 0.2 s per variant for 2 x 2 km
  --var CODE        Lua run before the variant (globals: detail, gullies, settings = the run's settings incl. tune);
                    "" = as is. Changes to landform or geology constants do not apply (that stage is cached).
  --reload          reload detail.lua and gullies.lua before every variant (to try code edits without restarting)
  --stats           print the land's slope shares (> 40, 50, 60 degrees) per variant

Uses LuaJIT like utg_run.py (--lua52 for Lua 5.2).
"""
import argparse, json, os, sys, time
import numpy as np
from PIL import Image, ImageDraw

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import utg_run as U

CAPTURE = r"""
local P = "ultimate_terrain_generator::/scripts/ultimate_terrain_generator/core/"
local cap = {}
local function hook(name)
    local m = require(P .. name)
    return m
end
local detail = hook("detail.lua")
local orig = detail.upsample
detail.upsample = function(...)
    cap.args = table.pack and table.pack(...) or { n = select("#", ...), ... }
    return orig(...)
end
local origT = detail.talus
detail.talus = function(H, Wf, Hf, walls, strength, ctx)
    cap.Wf, cap.Hf, cap.strength = Wf, Hf, strength
    return origT(H, Wf, Hf, walls, strength, ctx)
end
return cap
"""

VARIANT = r"""
return function(cap, code, win, reload)
    local unpack = table.unpack or unpack
    local P = "ultimate_terrain_generator::/scripts/ultimate_terrain_generator/core/"
    if reload then
        package.loaded = package.loaded or {}
        for _, n in ipairs({ "gullies.lua", "detail.lua", "rockerosion.lua" }) do _G.__utg_cache_drop(P .. n) end
    end
    local detail = require(P .. "detail.lua")
    local gullies = require(P .. "gullies.lua")
    local a = cap.args
    -- a fresh copy of the settings so a variant's tune changes do not leak into the next one
    local s = {}
    for k, v in pairs(a[6]) do s[k] = v end
    -- the run's tune as captured once (a variant must never change it for the next one)
    if not _G.__utg_tune0 then
        _G.__utg_tune0 = {}
        for k, v in pairs(a[6].tune or {}) do _G.__utg_tune0[k] = v end
    end
    local t = {}
    for k, v in pairs(_G.__utg_tune0) do t[k] = v end
    s.tune = t
    -- each variant starts from the constants as loaded
    _G.__utg_saved = _G.__utg_saved or {}
    for _, m in ipairs({ detail, gullies, require(P .. "rockerosion.lua") }) do
        local sv = _G.__utg_saved[m]
        if sv then for k, v in pairs(sv) do m[k] = v end
        else sv = {}; for k, v in pairs(m) do if type(v) ~= "function" then sv[k] = v end end; _G.__utg_saved[m] = sv end
    end
    if code ~= "" then
        local env = setmetatable({ detail = detail, gullies = gullies, rockerosion = require(P .. "rockerosion.lua"),
            settings = s }, { __index = _G })
        local f = assert(load(code, "variant", "t", env))
        if setfenv then setfenv(f, env) end -- LuaJIT's load ignores the env argument
        f()
    end
    -- all of the run's arguments, with the variant's settings, no frame budget and the window
    local args = {}
    for k = 1, math.max(a.n or 0, 14) do args[k] = a[k] end
    args[6], args[9], args[13] = s, nil, win
    local H, walls = detail.upsample(unpack(args, 1, math.max(a.n or 0, 14)))
    local rocker = (function() local ok, m = pcall(require, P .. "rockerosion.lua"); return ok and m or nil end)()
    if rocker and a[14] then rocker.run(H, a[3], a[4], a[14], a[12], a[2], s, a[8], nil, win) end
    detail.talus(H, a[3], a[4], walls, (s.tune and s.tune.talus) or 1, nil)
    -- window as a flat list, row by row (south first)
    local out, n = {}, 0
    for j = win[3], win[4] do
        local row = j * a[3] + 1
        for i = win[1], win[2] do n = n + 1; out[n] = H[row + i] end
    end
    return out
end
"""


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("case")
    ap.add_argument("--size", type=float)
    ap.add_argument("--set", action="append", default=[])
    ap.add_argument("--window", required=True)
    ap.add_argument("--var", action="append", default=[])
    ap.add_argument("--out", default=os.path.join(U.ROOT, "tools", "out", "iter.png"))
    ap.add_argument("--px", type=int, default=600)
    ap.add_argument("--reload", action="store_true")
    ap.add_argument("--stats", action="store_true")
    ap.add_argument("--lua52", action="store_true")
    a = ap.parse_args()

    with open(a.case, encoding="utf-8") as f:
        case = json.load(f)
    settings = case.setdefault("settings", {})
    if a.size:
        case["sizeX"] = case["sizeY"] = a.size
    for expr in a.set:
        U.apply_override(case if expr.startswith("size") else settings, expr)
    sizeX, sizeY = float(case.get("sizeX", 11264)), float(case.get("sizeY", case.get("sizeX", 11264)))

    runtime = U.lua52 if (a.lua52 or U.luajit21 is None) else U.luajit21
    lua = runtime.LuaRuntime(unpack_returned_tuples=True)
    host = lua.execute(U.LUA_HOST, U.CONTENT.replace("\\", "/"), U.PREFIX, U.H_SCALE, U.H_OFFSET)
    # let a variant drop a module from the host's require cache (find the cache table through the upvalue)
    lua.execute("""
        local i = 1
        while true do
            local n, v = debug.getupvalue(require, i)
            if not n then break end
            if n == "cache" then _G.__utg_cache_drop = function(k) v[k] = nil end end
            i = i + 1
        end
        _G.__utg_cache_drop = _G.__utg_cache_drop or function() end
    """)
    cap = lua.execute(CAPTURE)
    t0 = time.time()
    host.run(U.to_lua(lua, settings), sizeX, sizeY, None)
    print(f"pipeline once: {time.time() - t0:.1f} s")
    Wf, Hf = int(cap.args[3]), int(cap.args[4])

    x, y, w, h = (float(v) for v in a.window.split(","))
    i0, i1 = max(0, int(x / 4)), min(Wf - 1, int((x + w) / 4))
    j0, j1 = max(0, int(y / 4)), min(Hf - 1, int((y + h) / 4))
    win = lua.table(i0, i1, j0, j1)
    run_variant = lua.execute(VARIANT)

    panels = []
    for code in (a.var or [""]):
        t = time.time()
        flat = run_variant(cap, code, win, a.reload)
        arr = np.array([flat[k] for k in range(1, (i1 - i0 + 1) * (j1 - j0 + 1) + 1)], dtype=np.float64)
        Hh = np.flipud(arr.reshape(j1 - j0 + 1, i1 - i0 + 1))
        dt = time.time() - t
        gy, gx = np.gradient(Hh, 4.0)
        s = np.clip((gx * 0.6 - gy * 0.6 + 1) / np.sqrt(gx * gx + gy * gy + 1), 0, 1.3) / 1.3
        label = code or "(as is)"
        if a.stats:
            sl = np.hypot(gx, gy)[Hh > 1]
            st = "  ".join(f">{d}° {100 * (sl > np.tan(np.radians(d))).mean():.2f}%" for d in (40, 50, 60))
            print(f"{label}: {dt:.2f} s  {st}")
            label += "  " + st
        else:
            print(f"{label}: {dt:.2f} s")
        img = Image.fromarray((s * 255).astype(np.uint8))
        r = a.px / max(img.size)
        panels.append((img.resize((round(img.width * r), round(img.height * r)), Image.LANCZOS), label))

    W = sum(p.width for p, _ in panels) + 10 * (len(panels) - 1)
    sheet = Image.new("L", (W, max(p.height for p, _ in panels) + 30), 255)
    d, xx = ImageDraw.Draw(sheet), 0
    for p, label in panels:
        sheet.paste(p, (xx, 30))
        d.text((xx + 6, 8), label[:90], fill=0)
        xx += p.width + 10
    os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
    sheet.save(a.out)
    print("wrote", a.out)


if __name__ == "__main__":
    main()
