--[[
geology.lua - rock hardness on the coarse grid: bands, faults and inclusions (pure Lua 5.2). PROTOTYPE (M3a, 2026-11-30)

WHY
  landform.lua builds the land as the end state of erosion in UNIFORM rock: every valley, slope and ridge follows the
  same rules, so the land looks alike everywhere. Real ranges owe their variety to rock that wears at different rates:
  hard rock (limestone, granite) stands as walls, ridges and gorges, soft rock (shale, marl) is cleared into wide
  valleys and gentle slopes.

HOW
  K = hardness per coarse node, 0 (soft) .. 1 (hard).
  Bands: folded strata crop out parallel to the range. The top of the (smoothed) uplift U is the hard core; the band
    coordinate is the distance from it, so the bands run along every map type's mountains and repeat mirrored on both
    sides of the axis; in the foreland (low U) they fade into soft rock. A slow noise bends them, a few straight faults shift them.
  Inclusions: plutons (round, very hard, 2-4 km, in the mountains), hard lenses (small, stretched along the bands,
    in soft rock) and soft pockets on the pass cols (a pass follows weak rock through the hard core).
USE
  shape.K = geology.build(shape, g, seed, ctx)    -- landform.lua reads it (channel and hill slopes, slope limit, rough)
]]

local grid = require "ultimate_terrain_generator::/scripts/ultimate_terrain_generator/core/grid.lua"
local noise = require "ultimate_terrain_generator::/scripts/ultimate_terrain_generator/core/noise.lua"

local M = {}

local floor, sqrt, max, min, abs, exp, cos, sin = math.floor, math.sqrt, math.max, math.min, math.abs, math.exp, math.cos, math.sin

M.UNIT = 1200          -- metres: mean thickness of a band at the surface
M.FORELAND = { 0.0, 0.15 } -- uplift share over which the bands fade into the soft foreland (molasse)
M.BEND_WL = 4000       -- metres: wavelength of the bending noise
M.BEND = 0.6           -- units: how far the bands wander
M.CREST_R = 20         -- cells: box radius of the smoothing that leaves only the main crest (three passes, ~4 km)
M.CREST = 0.6          -- crest of the smoothed uplift (share of its top) that carries the hard core
M.CREST_MIN = 3000     -- metres: shorter crest pieces carry no core
M.CORE_W = 1500        -- metres: half-width of the hard core either side of the crest
M.HARD = { 0.1, 0.5, 0.9 } -- soft, medium, hard (core and pass pockets; the bands draw their own, below)
M.KINDS = { { 0.45, 0.03, 0.25 }, { 0.35, 0.35, 0.6 }, { 0.2, 0.7, 1.0 } } -- per kind: share, hardness from .. to
M.CORE_KINDS = { { 0.0, 0, 0 }, { 0.3, 0.4, 0.6 }, { 0.7, 0.7, 1.0 } } -- the core: hard with medium slivers
M.CORE_THICK = { 0.15, 0.4, 0.3, 0.9 } -- core units (UNIT): medium from .. to, hard from .. to
M.WITHIN = 0.12       -- hardness varies by this much inside a unit (wavelength WITHIN_WL)
M.WITHIN_WL = 900     -- metres
M.REGION = 20         -- cells: box radius of the regional mean (two passes, ~2.5 km at 64 m)
M.NEUTRAL = 0.75      -- share of the regional deviation from medium hardness taken out: geology shapes the land
                      -- locally (ribs, valleys) but does not lower or raise whole regions
M.POCKET_K = 0.45     -- pass pocket: weaker than the core, but not so soft that the col sinks below today's
M.EDGE = 0.08          -- units: blend at a band border
M.DIP_FORE = 0.02     -- strata: tilt of the beds in the foreland (m per m across the range: nearly flat)
M.DIP_CORE = 0.25     -- ... near the crest (steeply folded beds: ribs across the hillsides)
M.FAULTS = 3
M.PLUTON_AREA = 200e6  -- m^2 of map per pluton
M.LENS_AREA = 25e6     -- m^2 of map per hard lens
M.POCKET = { 1400, 800 } -- metres: soft pocket on a pass col, along and across the pass

local smoothstep = grid.smoothstep

function M.build(shape, g, seed, ctx)
	local w, h, cell = g.w, g.h, g.cell
	local n = w * h
	local sea, U = shape.sea, shape.U
	local r = noise.rng(noise.derive(seed, "geology"))
	local pn = noise.perlin(noise.derive(seed, "geobend"))
	local pw = noise.perlin(noise.derive(seed, "geowithin"))

	-- smoothed uplift, normalised over the land: 0 foreland .. 1 axis
	local us = {}
	for k = 1, n do us[k] = U[k] end
	grid.blur(us, w, h, 3, nil, ctx)
	grid.blur(us, w, h, 3, nil, ctx)
	local lo, hi = math.huge, -math.huge
	for k = 1, n do
		if not sea[k] then lo, hi = min(lo, us[k]), max(hi, us[k]) end
	end
	local span = max(hi - lo, 1e-9)

	-- the stratigraphic columns: units of random thickness, each with its own hardness, never two of a kind in a row.
	-- Bands: mostly soft and medium; hard units are rare and either thin (barely a rib) or a thick platform (walls,
	-- plateaus). Core: hard with thinner medium slivers, so the mountains of the core differ too.
	local function column(kinds, thick)
		local top, hv, last, acc = {}, {}, 0, 0
		for u = 1, 80 do
			local p, kd = r:next(), 1
			if p > kinds[1][1] then kd = p > kinds[1][1] + kinds[2][1] and 3 or 2 end
			if kd == last then kd = kd % 3 + 1 end
			if kinds[kd][1] == 0 then kd = 3 - (kd == 3 and 1 or 0) end
			local q = r:next()
			acc = acc + thick(kd, q)
			top[u], hv[u], last = acc, kinds[kd][2] + (kinds[kd][3] - kinds[kd][2]) * r:next(), kd
		end
		return { top = top, hv = hv }
	end
	local bands = column(M.KINDS, function(kd, q)
		if kd == 3 then return q < 0.5 and 0.2 + 0.4 * q or 0.9 + 1.6 * q end
		return 0.3 + 0.9 * q
	end)
	local ct = M.CORE_THICK
	local coreCol = column(M.CORE_KINDS, function(kd, q)
		if kd == 2 then return ct[1] + (ct[2] - ct[1]) * q end
		return ct[3] + (ct[4] - ct[3]) * q
	end)
	local faults = {}
	for i = 1, M.FAULTS do
		local a = r:next() * math.pi
		faults[i] = { x = r:next() * w * cell, y = r:next() * h * cell, c = cos(a), s = sin(a), off = (r:next() - 0.5) * 1.2 }
	end
	local function hardness(c, b)
		local top, hv = c.top, c.hv
		local u = 1
		while u < #top and top[u] < b do u = u + 1 end
		local K = hv[u]
		-- blend into the next unit near the border
		if u < #top then K = K + (hv[u + 1] - K) * smoothstep(top[u] - M.EDGE, top[u] + M.EDGE, b) end
		return K
	end

	-- distance from the crest line of the much smoother uplift (metres). A crest runs on over a saddle; a height
	-- threshold split the core at every pass notch and the bands closed in rings around each piece
	local uc = {}
	for k = 1, n do uc[k] = (us[k] - lo) / span end
	for _ = 1, 3 do grid.blur(uc, w, h, M.CREST_R, nil, ctx) end
	local chi = -math.huge
	for k = 1, n do if not sea[k] then chi = max(chi, uc[k]) end end
	local t, seeds, isCrest = {}, { n = 0, x = {}, y = {}, off = {}, node = {} }, {}
	for k = 1, n do
		t[k] = (us[k] - lo) / span
		local i, j = (k - 1) % w, floor((k - 1) / w)
		local crest = false
		if uc[k] > M.CREST * chi and i > 0 and i < w - 1 and j > 0 and j < h - 1 then
			local v = uc[k]
			-- a maximum across the direction in which the surface bends down most (the direction across the ridge);
			-- any of the four directions also caught the bumps along the crest and drew blobs across it
			local best, cv = 0, 0
			for _, d in ipairs({ 1, w, w + 1, w - 1 }) do
				local c = (uc[k - d] + uc[k + d] - 2 * v) / ((d == 1 or d == w) and 1 or 2)
				if c < cv then best, cv = d, c end
			end
			crest = best > 0 and v >= uc[k - best] and v >= uc[k + best]
		end
		isCrest[k] = crest
	end
	-- keep only long crest pieces: a short one (a side summit of the smoothed uplift) drew rings around itself
	local seen = {}
	for k0 = 1, n do
		if isCrest[k0] and not seen[k0] then
			local piece, stack = {}, { k0 }
			seen[k0] = true
			while #stack > 0 do
				local k = table.remove(stack)
				piece[#piece + 1] = k
				local i, j = (k - 1) % w, floor((k - 1) / w)
				for dj = -1, 1 do
					for di = -1, 1 do
						local ii, jj = i + di, j + dj
						local q = jj * w + ii + 1
						if ii >= 0 and ii < w and jj >= 0 and jj < h and isCrest[q] and not seen[q] then
							seen[q] = true
							stack[#stack + 1] = q
						end
					end
				end
			end
			if #piece * cell >= M.CREST_MIN then
				for _, k in ipairs(piece) do
					local id = seeds.n + 1
					seeds.n, seeds.node[id], seeds.off[id] = id, k, M.CORE_W -- negative distance inside the core
					seeds.x[id], seeds.y[id] = ((k - 1) % w) * cell, floor((k - 1) / w) * cell
				end
			end
		end
	end
	local _, dist = grid.nearestSeed(w, h, cell, seeds, nil, ctx)
	local K, PHI = {}, {}
	for k = 1, n do
		if ctx and k % 4096 == 0 then ctx.tick() end
		local x, y = ((k - 1) % w) * cell, floor((k - 1) / w) * cell
		local tk = t[k]
		local b = min(dist[k], 1e7) / M.UNIT + M.BEND * noise.fbm(pn, x / M.BEND_WL, y / M.BEND_WL, 3, 0.5)
		for _, f in ipairs(faults) do
			if (x - f.x) * f.s - (y - f.y) * f.c > 0 then b = b + f.off end
		end
		-- the bands outside the core edge (b > 0), the core's own column inside it (counted from the edge inwards); the
		-- edge wanders with the bands
		local Kb = hardness(bands, max(0, b))
		Kb = Kb + (hardness(coreCol, max(0, -b)) - Kb) * (1 - smoothstep(-0.1, 0.1, b))
		Kb = Kb + M.WITHIN * noise.fbm(pw, x / M.WITHIN_WL, y / M.WITHIN_WL, 2, 0.5)
		K[k] = M.HARD[1] + (Kb - M.HARD[1]) * smoothstep(M.FORELAND[1], M.FORELAND[2], tk)
		-- strata (detail.lua): the beds' height offset. Near the crest the beds stand steep (folded up: the offset
		-- grows quickly with the distance across the range), in the foreland they lie almost flat
		local dip = M.DIP_FORE + (M.DIP_CORE - M.DIP_FORE) * smoothstep(0.25, 0.75, uc[k] / chi)
		PHI[k] = dip * b * M.UNIT
	end

	-- inclusions: ellipses with a wobbly edge; along = band direction (across the uplift gradient)
	local wob = noise.perlin(noise.derive(seed, "geowob"))
	local function ellipse(cx, cy, ra, rb, ax, ay, fn)
		local R = max(ra, rb) * 1.3
		local i0, i1 = max(0, floor((cx - R) / cell)), min(w - 1, floor((cx + R) / cell) + 1)
		local j0, j1 = max(0, floor((cy - R) / cell)), min(h - 1, floor((cy + R) / cell) + 1)
		for j = j0, j1 do
			for i = i0, i1 do
				local k = j * w + i + 1
				local dx, dy = i * cell - cx, j * cell - cy
				local a, b = (dx * ax + dy * ay) / ra, (-dx * ay + dy * ax) / rb
				local d = sqrt(a * a + b * b) + 0.2 * wob(i * cell / 600, j * cell / 600)
				if d < 1.1 then fn(k, 1 - smoothstep(0.85, 1.1, d)) end
			end
		end
	end
	local function alongAt(k) -- unit vector along the bands at node k
		local i, j = (k - 1) % w, floor((k - 1) / w)
		local gx = us[j * w + min(i + 1, w - 1) + 1] - us[j * w + max(i - 1, 0) + 1]
		local gy = us[min(j + 1, h - 1) * w + i + 1] - us[max(j - 1, 0) * w + i + 1]
		local l = sqrt(gx * gx + gy * gy)
		if l < 1e-12 then return 1, 0 end
		return -gy / l, gx / l
	end
	local area = w * h * cell * cell
	local function pick(test, tries)
		for _ = 1, tries do
			local k = r:int(1, n)
			if not sea[k] and test(k) then return k end
		end
	end
	for _ = 1, max(1, floor(area / M.PLUTON_AREA + 0.5)) do
		local k = pick(function(k) return t[k] > 0.3 and dist[k] > 0 end, 200) -- beside the core, not in it
		if k then
			local ra = 1000 + 1000 * r:next()
			ellipse(((k - 1) % w) * cell, floor((k - 1) / w) * cell, ra, ra * (0.7 + 0.3 * r:next()), 1, 0,
				function(q, m) K[q] = max(K[q], m * 1.0 + (1 - m) * K[q]) end)
		end
	end
	for _ = 1, floor(area / M.LENS_AREA + 0.5) do
		local k = pick(function(k) return K[k] < 0.3 end, 50)
		if k then
			local ax, ay = alongAt(k)
			ellipse(((k - 1) % w) * cell, floor((k - 1) / w) * cell, 500 + 600 * r:next(), 250 + 200 * r:next(), ax, ay,
				function(q, m) K[q] = max(K[q], K[q] + (0.85 - K[q]) * m) end)
		end
	end
	-- soft pockets on the pass cols (the highest uplift along each pass axis)
	for _, c in ipairs(shape.corridors or {}) do
		local best, bq = -1, 1
		for q = 1, #c.x do
			local i, j = floor(c.x[q] / cell + 0.5), floor(c.y[q] / cell + 0.5)
			if i >= 0 and i < w and j >= 0 and j < h and us[j * w + i + 1] > best then best, bq = us[j * w + i + 1], q end
		end
		local q0, q1 = max(1, bq - 1), min(#c.x, bq + 1)
		local dx, dy = c.x[q1] - c.x[q0], c.y[q1] - c.y[q0]
		local l = max(sqrt(dx * dx + dy * dy), 1e-9)
		ellipse(c.x[bq], c.y[bq], M.POCKET[1], M.POCKET[2], dx / l, dy / l,
			function(q, m) K[q] = K[q] + (min(K[q], M.POCKET_K) - K[q]) * m end)
	end
	grid.blur(K, w, h, 1, nil, ctx)
	for k = 1, n do if sea[k] then K[k] = M.HARD[2] end end
	-- regionally neutral: pull the mean over a few km towards medium hardness
	local reg = {}
	for k = 1, n do reg[k] = K[k] end
	grid.blur(reg, w, h, M.REGION, nil, ctx)
	grid.blur(reg, w, h, M.REGION, nil, ctx)
	for k = 1, n do K[k] = max(0, min(1, K[k] - M.NEUTRAL * (reg[k] - M.HARD[2]))) end
	return K, PHI
end

return M
