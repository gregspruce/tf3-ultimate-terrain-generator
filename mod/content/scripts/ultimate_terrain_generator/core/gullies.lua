--[[
gullies.lua - erosion-like texture: spurs and gullies that run downhill on every slope (pure Lua 5.2).

WHY (run 6, 2026-10-07)
  After the run 5 rework our relief per wavelength band matched vanilla Temperate, yet the owner still saw hills and
  mountains as "too smooth / blended". Close-up hillshades showed why: vanilla mountains are cut by ridges and
  gullies that run straight down the slopes and branch (the look of water erosion); ours had smooth slopes with an
  isotropic noise "orange peel" on top. Measured on the run 6 exports (hill land, |curvature| p90 at 8 m / 32 m):
  vanilla 15.5 / 5.9, ours 4-9 / 2-5. Real erosion is far too slow in Lua at 4 m on a 16 km map, so this module
  draws its result directly.

HOW (Gabor stripes aligned with the slope)
  Each point sums cosine stripes from the 3 x 3 nearest cells of a jittered lattice (cell = one wavelength); the
  stripes' crests run along the local downhill direction, and every cell's stripes are shifted by its jittered centre
  and flipped by its own random sign. Where neighbouring cells agree the stripes are clear spurs and gullies; where
  they disagree they fade, merge or end, which reads as branching. The sign (phase 0 or pi) rather than a free phase
  keeps each cell's stripes symmetric in the slope direction: across a ridge or valley line the downhill direction
  flips, and a free phase drew a dotted seam along every crest (seen in the first previews, 2026-10-07). Two octaves: the second follows the slope of the land plus the first octave, so small side gullies
  run down the flanks of the big spurs (the herringbone pattern of eroded hills).
  Depth = K x local slope x wavelength: steep mountainsides are deeply dissected, gentle slopes barely, flat land
  (towns, stations, floodplains, pass floors) not at all. That keeps the playability rules: the texture never adds
  relief to buildable flat ground.

COST
  Computed on a TEXTURE grid of T metres (16 m: >= 7 samples per wavelength), only where the land is rough, row
  by row on demand, so memory stays at a few rows; detail.lua interpolates it to 4 m (Catmull-Rom). Measured in
  Lua 5.2: ~0.8 s per million texture nodes per octave (16 km map: about 1 M nodes, most of them skipped on plains).

USE (from detail.lua)
  local f = gullies.new(hc, rough, g, settings, seed, Wf, Hf, ctx)   -- nil when no texture is wanted
  f.T, f.RT, f.w, f.h                                   -- texture cell (m), 4 m nodes per cell, grid size
  local row = f:row(jt)                                 -- array (index it + 1) of metres to add, cached
]]

local grid = require "ultimate_terrain_generator::/scripts/ultimate_terrain_generator/core/grid.lua"
local noise = require "ultimate_terrain_generator::/scripts/ultimate_terrain_generator/core/noise.lua"

local M = {}

local floor, sqrt, cos, sin, min, max = math.floor, math.sqrt, math.cos, math.sin, math.min, math.max
local PI2 = 2 * math.pi

local smoothstep = grid.smoothstep

M.T = 16          -- metres: texture grid cell
M.LAMBDA1 = 300   -- metres: spacing of the main spurs and gullies (vanilla mountains: ~150-300 m)
M.LAMBDA2 = 115   -- metres: side gullies on the spurs
M.K1 = 0.11       -- depth of the main gullies per (slope x wavelength): slope 0.4 -> 13 m
M.K2 = 0.065      -- depth of the side gullies per (slope x wavelength)
M.BEND = 1.0      -- how strongly side gullies follow the main spurs' flanks
M.JITTER = 0.35   -- lattice jitter (cells): breaks the lattice regularity
M.RADIUS2 = (1.5 - M.JITTER) ^ 2 -- squared reach (cells); larger would need cells outside the 3 x 3 searched
M.VARY = 0.6      -- depth varies by up to +-60 % over areas of ~VARY_WL, so not every slope is cut alike
M.VARY_WL = 1800  -- metres
M.WARP = 0.5      -- bends the gullies: the pattern is shifted by up to WARP x LAMBDA1 over ~WARP_WL
M.WARP_WL = 700   -- metres
M.SCALES = { 165, 300, 550 } -- metres: spacing of the main gullies; each place blends two neighbouring ones
M.SCALE_WL = 3000 -- metres: size of the areas over which the spacing changes
M.SCALE_RELIEF = { 20, 70 } -- metres: local relief (spread of the heights over ~1 km) from small to large gullies
M.SIDE_FROM = { 170, 280 } -- metres: side gullies fade in on main gullies of this spacing (too close on small ones)
M.MAIN_COH = { 0.55, 0.9 } -- the same for the main gullies, a narrower band
M.CREST_COH = { 0.5, 0.85 } -- coherence of the slope direction (3 x 3 coarse nodes) below which side gullies fade:
                            -- on a ridge or valley line both sides drew side gullies at opposite angles (a zipper)
M.LATTICE = 256   -- random-table period (cells): 77 km at LAMBDA1, never visible

-- Per-seed lattice tables: jitter x, y and phase per cell
local function lattice(seed, ctx)
	local r = noise.rng(noise.derive(seed, "gullies"))
	local N = M.LATTICE
	local jx, jy, ph = {}, {}, {}
	for k = 0, N * N - 1 do
		if ctx and k % 4096 == 0 then ctx.tick() end
		jx[k] = 0.5 + (r:next() - 0.5) * 2 * M.JITTER
		jy[k] = 0.5 + (r:next() - 0.5) * 2 * M.JITTER
		ph[k] = r:next() < 0.5 and 0 or PI2 * 0.5 -- a sign, not a free phase (header: seams on ridges)
	end
	return jx, jy, ph
end

--[[ Stripes at lattice position (u, v) (cells); (qx, qy) = unit vector ACROSS the slope, so the phase changes
  across the slope and the crests run downhill. Returns the value (about -1 .. 1) and d(value)/d(phase), from
  which the caller gets the gradient of the stripes (per cell: times 2 pi along q). ]]
local function gabor(u, v, qx, qy, jx, jy, ph)
	local N = M.LATTICE
	local iu, iv = floor(u), floor(v)
	local acc, dacc, w2 = 0, 0, 0
	local r2, inv = M.RADIUS2, 1 / M.RADIUS2
	for cj = iv - 1, iv + 1 do
		local rj = (cj % N) * N
		for ci = iu - 1, iu + 1 do
			local k = rj + ci % N
			local ex, ey = u - ci - jx[k], v - cj - jy[k]
			local d2 = ex * ex + ey * ey
			if d2 < r2 then
				local w = 1 - d2 * inv
				w = w * w
				local s = PI2 * (ex * qx + ey * qy) + ph[k]
				acc = acc + w * cos(s)
				dacc = dacc - w * sin(s)
				w2 = w2 + w * w
			end
		end
	end
	if w2 <= 0 then return 0, 0 end
	local norm = 1 / sqrt(w2) -- keeps the variance steady where few cells overlap
	return acc * norm, dacc * norm
end

-- The same stripes without the derivative (the last octave needs no direction for a further one)
local function gaborValue(u, v, qx, qy, jx, jy, ph)
	local N = M.LATTICE
	local iu, iv = floor(u), floor(v)
	local acc, w2 = 0, 0
	local r2, inv = M.RADIUS2, 1 / M.RADIUS2
	for cj = iv - 1, iv + 1 do
		local rj = (cj % N) * N
		for ci = iu - 1, iu + 1 do
			local k = rj + ci % N
			local ex, ey = u - ci - jx[k], v - cj - jy[k]
			local d2 = ex * ex + ey * ey
			if d2 < r2 then
				local w = 1 - d2 * inv
				w = w * w
				acc = acc + w * cos(PI2 * (ex * qx + ey * qy) + ph[k])
				w2 = w2 + w * w
			end
		end
	end
	if w2 <= 0 then return 0 end
	return acc / sqrt(w2)
end

-- hc = coarse heights, rough = coarse roughness 0..1 (landform.lua), g = coarse grid { w, h, cell }
-- ctx (optional): ticked while the tables are built, so a frame-budget runner can pause (pipeline.job)
function M.new(hc, rough, g, settings, seed, Wf, Hf, ctx)
	local strength = (settings.tune and settings.tune.gullies) or 1
	if strength <= 0 then return nil end
	local wc, hcN, cell = g.w, g.h, g.cell
	-- coarse gradient (central differences), read bilinearly per texture node
	local GX, GY = {}, {}
	for j = 0, hcN - 1 do
		if ctx then ctx.tick() end
		for i = 0, wc - 1 do
			local k = j * wc + i + 1
			local il, ir = i > 0 and k - 1 or k, i < wc - 1 and k + 1 or k
			local jd, ju = j > 0 and k - wc or k, j < hcN - 1 and k + wc or k
			GX[k] = (hc[ir] - hc[il]) / (cell * ((il ~= k and ir ~= k) and 2 or 1))
			GY[k] = (hc[ju] - hc[jd]) / (cell * ((jd ~= k and ju ~= k) and 2 or 1))
		end
	end
	-- coarse rows with any roughness (texture rows elsewhere are zero)
	local roughRow = {}
	for j = 0, hcN - 1 do
		local any = false
		for i = 0, wc - 1 do
			if rough[j * wc + i + 1] > 0 then any = true break end
		end
		roughRow[j] = any
	end
	-- per coarse node: depth factor (1 +- VARY, never 0: changes how deep, never where) and pattern shift
	local DM, WX, WY, pf = {}, {}, {}, noise.perlin(noise.derive(seed, "gullydepth"))
	for k = 1, wc * hcN do
		if ctx and k % 4096 == 0 then ctx.tick() end
		local i, j = (k - 1) % wc, floor((k - 1) / wc)
		DM[k] = 1 + M.VARY * max(-1, min(1, 1.6 * noise.fbm(pf, i * cell / M.VARY_WL, j * cell / M.VARY_WL, 2, 0.5)))
		local u, v, a = i * cell / M.WARP_WL, j * cell / M.WARP_WL, M.WARP * M.LAMBDA1
		WX[k], WY[k] = a * pf(u + 91.7, v), a * pf(u, v - 53.3)
	end
	-- per coarse node: gully scale (0 .. #SCALES - 1): large on big relief, small on low hills, varied by area; and
	-- the coherence of the slope direction (low on ridges and valley lines)
	local SC, COH = {}, {}
	do
		local n = wc * hcN
		local mean, var = {}, {}
		for k = 1, n do mean[k] = hc[k] end
		grid.blur(mean, wc, hcN, 8, nil, ctx)
		for k = 1, n do var[k] = (hc[k] - mean[k]) ^ 2 end
		grid.blur(var, wc, hcN, 8, nil, ctx)
		local ps = noise.perlin(noise.derive(seed, "gullyscale"))
		local top = #M.SCALES - 1
		for k = 1, n do
			if ctx and k % 4096 == 0 then ctx.tick() end
			local i, j = (k - 1) % wc, floor((k - 1) / wc)
			local rel = smoothstep(M.SCALE_RELIEF[1], M.SCALE_RELIEF[2], sqrt(var[k]))
			local reg = 0.5 + 0.9 * noise.fbm(ps, i * cell / M.SCALE_WL, j * cell / M.SCALE_WL, 2, 0.5)
			SC[k] = max(0, min(top, top * (0.55 * rel + 0.45 * reg)))
			local sx, sy, sm = 0, 0, 0
			for dj = max(0, j - 1), min(hcN - 1, j + 1) do
				for di = max(0, i - 1), min(wc - 1, i + 1) do
					local q = dj * wc + di + 1
					sx, sy, sm = sx + GX[q], sy + GY[q], sm + sqrt(GX[q] ^ 2 + GY[q] ^ 2)
				end
			end
			COH[k] = sm > 1e-9 and sqrt(sx * sx + sy * sy) / sm or 1
		end
	end
	local jx, jy, ph = lattice(seed, ctx)
	local T = M.T
	local RT = floor(T / 4 + 0.5)
	-- one spare node past each far edge: the cubic reads up to two cells beyond the last 4 m node
	local f = { T = T, RT = RT, w = floor((Wf - 1) / RT) + 3, h = floor((Hf - 1) / RT) + 3 }
	local zero = {}
	for it = 1, f.w do zero[it] = 0 end
	local cache = {}
	local l1, l2 = M.LAMBDA1, M.LAMBDA2
	local k1, k2 = M.K1 * strength, M.K2 * strength
	local bend = M.BEND
	local s2 = 37.17 -- octave offset (cells) so the two octaves do not share lattice points

	local function compute(jt)
		local y = jt * T
		local fy = y / cell
		local jc = min(floor(fy), hcN - 2)
		local ty = min(1, fy - jc) -- the spare rows past the far edge repeat the last one
		if not (roughRow[jc] or roughRow[jc + 1]) then return zero end
		local out = {}
		local r0, r1 = jc * wc, (jc + 1) * wc
		for it = 0, f.w - 1 do
			local x = it * T
			local fx = x / cell
			local ic = min(floor(fx), wc - 2)
			local tx = min(1, fx - ic)
			local a, b, c, d = r0 + ic + 1, r0 + ic + 2, r1 + ic + 1, r1 + ic + 2
			local w00, w10, w01, w11 = (1 - tx) * (1 - ty), tx * (1 - ty), (1 - tx) * ty, tx * ty
			local r = w00 * rough[a] + w10 * rough[b] + w01 * rough[c] + w11 * rough[d]
			local val = 0
			if r > 0.01 then
				local m = w00 * DM[a] + w10 * DM[b] + w01 * DM[c] + w11 * DM[d]
				local xw = x + w00 * WX[a] + w10 * WX[b] + w01 * WX[c] + w11 * WX[d]
				local yw = y + w00 * WY[a] + w10 * WY[b] + w01 * WY[c] + w11 * WY[d]
				local gx = w00 * GX[a] + w10 * GX[b] + w01 * GX[c] + w11 * GX[d]
				local gy = w00 * GY[a] + w10 * GY[b] + w01 * GY[c] + w11 * GY[d]
				local sl = sqrt(gx * gx + gy * gy)
				if sl > 1e-4 then
					-- main spurs: crests along the downhill direction, at two neighbouring scales blended (power kept)
					local qx, qy = gy / sl, -gx / sl
					local sc = w00 * SC[a] + w10 * SC[b] + w01 * SC[c] + w11 * SC[d]
					local i0 = min(floor(sc), #M.SCALES - 2)
					local fs = (sc - i0) * 1.5707963
					local wa, wb = cos(fs), sin(fs)
					local la, lb = M.SCALES[i0 + 1], M.SCALES[i0 + 2]
					local va, dva = gabor(xw / la + 11.3 * i0, yw / la, qx, qy, jx, jy, ph)
					local vb, dvb = gabor(xw / lb + 11.3 * (i0 + 1), yw / lb, qx, qy, jx, jy, ph)
					local aa, ab = k1 * sl * la * r * m * wa, k1 * sl * lb * r * m * wb
					local v1 = wa * va + wb * vb
					-- side gullies follow the slope of land + main spurs
					local bb = bend * PI2 * (aa * dva / la + ab * dvb / lb)
					local tx2, ty2 = gx + bb * qx, gy + bb * qy
					local st = sqrt(tx2 * tx2 + ty2 * ty2)
					local v2 = 0
					if st > 1e-4 then
						v2 = gaborValue(xw / l2 + s2, yw / l2 - s2, ty2 / st, -tx2 / st, jx, jy, ph)
					end
					-- side gullies only on the flanks of the main ones: in their floor (and on their crest) the side
					-- gullies of both flanks meet at opposite angles and drew a row of pits and bumps (2026-11-30); the
					-- same on ridge and valley lines of the land (coherence); none on small main gullies (too close)
					local coh = w00 * COH[a] + w10 * COH[b] + w01 * COH[c] + w11 * COH[d]
					local side = max(0, 1 - v1 * v1) ^ 2 * smoothstep(M.CREST_COH[1], M.CREST_COH[2], coh)
						* smoothstep(M.SIDE_FROM[1], M.SIDE_FROM[2], wa * wa * la + wb * wb * lb)
					-- main gullies too run out on ridge and valley lines: there the slope direction turns round within a few
					-- metres and the pattern turned with it faster than the 16 m grid can follow (a dotted seam)
					val = (aa * va + ab * vb) * smoothstep(M.MAIN_COH[1], M.MAIN_COH[2], coh) + k2 * min(st, 1) * l2 * r * m * v2 * side
				end
			end
			out[it + 1] = val
		end
		return out
	end

	function f.row(self, jt)
		local row = cache[jt]
		if row == nil then
			row = compute(min(jt, self.h - 1))
			cache[jt] = row
			cache[jt - 4] = nil -- rows are read in order: keep a few
		end
		return row
	end
	return f
end

return M
