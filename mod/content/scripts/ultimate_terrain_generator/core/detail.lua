--[[
detail.lua - from the coarse landform to the full 4 m heightmap the game uses (pure Lua 5.2).

DESIGN RULE: coarse internal processing is fine as long as the final map has full detail. So:
  M.upsample  Catmull-Rom (cubic) interpolation of the coarse heights to every 4 m node, separable (rows, then
              columns), so curves stay smooth without the creases of bilinear interpolation. Then detail from two
              tileable fractal textures (different scales, so the repeat is not visible), faded in from +3 m
              upwards and scaled by Relief: floodplains and beaches stay perfectly flat for building, hills
              and mountains get rock-scale texture where landform marks the ground rough (hill country, steep
              ground; never on pass floors). Land squares whose four coarse corners are all land are
              kept above +0.4 m: interpolation never leaves a puddle on a floodplain.
  Erosion texture (gullies.lua): spurs and gullies running downhill, depth from the local slope, added with the
              same height fade (and never cutting more than half the height above it).
  M.carve     every river course is cut at full resolution: water-line width w, flat bed at -d, banks of
              1:4 up to 0 m at w / 2 and on up to the floodplain (the cross-section ships use, probe E5b).
              Only lowers terrain, so junctions and mouths merge by themselves.

COST (11 km map, 2817^2 = 7.9 M nodes): one pass over all nodes with ~10 operations each, plus the river
corridors.
]]

local noise = require "ultimate_terrain_generator::/scripts/ultimate_terrain_generator/core/noise.lua"
local gullies = require "ultimate_terrain_generator::/scripts/ultimate_terrain_generator/core/gullies.lua"

local M = {}

local floor, ceil, max, min, sqrt = math.floor, math.ceil, math.max, math.min, math.sqrt

-- metres, per Relief (Gentle .. Mountainous), times landform's roughness (hill country, steep ground). Run 5: 1.4 m at
-- Gentle everywhere above 3 m read as smooth plastic; vanilla hills carry ~3 m RMS at 16-48 m wavelengths.
M.DETAIL_AMP = { 5.0, 5.75, 6.5, 7.25, 8.0 }
M.DETAIL_FROM, M.DETAIL_FULL = 3, 18  -- detail fades in between these heights (m)
M.GUARD = 0.4                          -- minimum height of land squares (m)
M.DETAIL_FLOOR = 0.5                   -- m: detail and gullies never take land that was above +3 m below this
M.TILE = 256
M.STRATA_FROM = -100   -- metres: rock layers from .. to (after dip and fold)
M.STRATA_TO = 1500
M.STRATA_T = { 15, 70, 25, 140 } -- metres: thickness of soft beds from .. to, hard beds from .. to
M.STRATA_HARD_SHARE = 0.35 -- share of the beds that are hard
M.STRATA_WALL = 2.5    -- slope of a hard bed's wall (68 degrees)
M.STRATA_DIP = 0.04    -- m per m: tilt of the beds
M.STRATA_FOLD = 60     -- metres: up and down of the beds by a slow fold
M.STRATA_FOLD_WL = 2500
M.STRATA_FACIES = 0.55 -- how much of a hard bed is hard along its run (higher: longer walls)
M.STRATA_FACIES_WL = 4000-- metres: a hard bed changes along its run over this distance
M.WALL_K = 0.55      -- rock walls: hardness of the boundary they stand on (hard rock above, softer below)
M.WALL_EDGE = 0.025  -- hardness either side of WALL_K over which the wall rises (~10-20 m wide)
M.WALL_BACK = 0.3    -- hardness beyond the wall over which its raise fades out uphill
M.WALL_H = 90        -- metres: highest wall (varied by area down to ~10 %)
M.WALL_WL = 600      -- metres: wavelength of the wall height variation
M.STEP_FROM = 25     -- metres: no rock walls below this height
M.SHIP_BED = 2.6 -- metres: least depth of a ship channel where it runs on into shallow water

local function catmull(t)
	local t2, t3 = t * t, t * t * t
	return (-t3 + 2 * t2 - t) * 0.5, (3 * t3 - 5 * t2 + 2) * 0.5, (-3 * t3 + 4 * t2 + t) * 0.5, (t3 - t2) * 0.5
end

-- rough: coarse detail factor 0..1 (landform.lua: hill country and steep ground; 0 on plains and pass floors)
-- steps: coarse rock-step strength 0..1 (landform.lua, from geology; nil = none)
-- win (optional, tools only): { i0, i1, j0, j1 } 4 m nodes; only this window is computed (H holds nothing elsewhere)
-- strata: coarse strength of the rock layers 0..1 (landform.lua, steep ground with geology; nil = none)
function M.upsample(hc, g, Wf, Hf, kind, settings, preset, seed, ctx, rough, steps, K, win, strata, strataSl, phi)
	local R = floor(g.cell / 4 + 0.5)
	local wc, hcN = g.w, g.h
	local W0, W1, W2, W3 = {}, {}, {}, {}
	for ph = 0, R - 1 do
		W0[ph], W1[ph], W2[ph], W3[ph] = catmull(ph / R)
	end
	local col0, colPh = {}, {}
	for i = 0, Wf - 1 do
		col0[i], colPh[i] = floor(i / R), i % R
	end

	-- pass 1: every coarse row at full x resolution
	local function rows(src)
		local out = {}
		for jc = 0, hcN - 1 do
			local row = jc * wc
			local base = jc * Wf + 1
			for i = 0, Wf - 1 do
				local ic, ph = col0[i], colPh[i]
				local a = src[row + (ic > 0 and ic - 1 or 0) + 1]
				local b = src[row + ic + 1]
				local c = src[row + (ic + 1 < wc and ic + 1 or wc - 1) + 1]
				local d = src[row + (ic + 2 < wc and ic + 2 or wc - 1) + 1]
				out[base + i] = W0[ph] * a + W1[ph] * b + W2[ph] * c + W3[ph] * d
			end
			if ctx then ctx.tick() end
		end
		return out
	end
	local tmp = rows(hc)
	local tmpC = rows(rough)
	-- rock walls: where a hard bed lies uphill of softer rock (landform: steps = strength there), the hard side is
	-- raised along the boundary (K = WALL_K): a wall of up to WALL_H metres facing downhill, a few metres wide, and the
	-- raise fades out uphill over WALL_BACK of hardness (the slope above the wall is gentler). A slow noise wobbles the
	-- boundary and varies the height. Applied to the base before the detail, so the texture and the gullies cut the
	-- walls. (Remapping the height into steps drew bands along the contour lines, 2026-11-30.)
	local tmpK = K and steps and rows(K)
	local tmpS = steps and rows(steps)
	-- coarse cells whose cubic stencil reads any wall strength (others skip the wall work per 4 m node)
	local stepCell = {}
	if steps then
		for jc = 0, hcN - 1 do
			for ic = 0, wc - 1 do
				local any = false
				for jj = max(0, jc - 1), min(hcN - 1, jc + 2) do
					for ii = max(0, ic - 1), min(wc - 1, ic + 2) do
						if steps[jj * wc + ii + 1] > 0.01 then any = true break end
					end
					if any then break end
				end
				stepCell[jc * wc + ic + 1] = any
			end
		end
	end
	local stepRow = {}
	if steps then
		for jc = 0, hcN - 1 do
			local any = false
			for jj = max(0, jc - 1), min(hcN - 1, jc + 2) do
				for ic = 0, wc - 1 do
					if steps[jj * wc + ic + 1] > 0.01 then any = true break end
				end
				if any then break end
			end
			stepRow[jc] = any
		end
	end
	local sn = steps and noise.perlin(noise.derive(seed, "rocksteps"))
	local WK, WB, WWL = M.WALL_K, M.WALL_BACK, M.WALL_WL
	local wcache = {}
	local stepFrom = M.STEP_FROM
	-- (each column is computed when a wall first reads it: most of a row has no wall, and the noise was most of the
	-- wall time)
	local function wallCol(r, p)
		local it = floor((p - 1) / 2)
		local x, y = it * 16, r.y
		local a = 0.06 * sn(x / 260, y / 260) + 0.03 * sn(x / 90 + 5.3, y / 90 - 2.1)
		local b = sn(x / WWL + 31.7, y / WWL - 12.2)
		rawset(r, 2 * it + 1, a)
		rawset(r, 2 * it + 2, b)
		return (p % 2 == 1) and a or b
	end
	local wallMeta = { __index = wallCol }
	local function wallNoise(jt) -- per 16 m row: { wobble, height noise } per 16 m column
		local r = wcache[jt]
		if r then return r end
		r = setmetatable({ y = jt * 16 }, wallMeta)
		wcache[jt] = r
		wcache[jt - 3] = nil
		return r
	end
	--[[ Strata: the rock is a pile of beds (STRATA_*): their tops lie on a gently tilted, slowly folded surface, each bed
	  has its own thickness and hardness, and a bed's hardness changes along it (facies), so a hard bed thins out and
	  ends. On steep ground (strata strength) the base surface is reshaped bed by bed: a hard bed stands as a wall
	  (STRATA_HARD times the hillside's slope), a soft bed lies back as a band (STRATA_SOFT); per pair of beds the
	  average slope stays. The walls are as high as the hard beds are thick (tens to over a hundred metres). ]]
	local tmpT = strata and rows(strata)
	local tmpTS = strata and strataSl and rows(strataSl)
	local tmpP = strata and phi and rows(phi)
	local beds, bedAt
	if strata then
		local r = noise.rng(noise.derive(seed, "strata"))
		beds = {}
		local z = M.STRATA_FROM
		while z < M.STRATA_TO do
			local hard = r:next() < M.STRATA_HARD_SHARE
			local t = hard and (M.STRATA_T[3] + (M.STRATA_T[4] - M.STRATA_T[3]) * r:next() ^ 1.5)
				or (M.STRATA_T[1] + (M.STRATA_T[2] - M.STRATA_T[1]) * r:next())
			beds[#beds + 1] = { z0 = z, z1 = z + t, hard = hard and (0.6 + 0.4 * r:next()) or 0, id = #beds + 1 }
			z = z + t
		end
		-- lookup by metre
		bedAt = {}
		local b = 1
		for m = 0, floor(M.STRATA_TO - M.STRATA_FROM) do
			local zz = M.STRATA_FROM + m
			while beds[b].z1 <= zz and b < #beds do b = b + 1 end
			bedAt[m] = b
		end
	end
	local dipA = noise.rng(noise.derive(seed, "stratadip")):next() * 2 * math.pi
	local sdx, sdy = M.STRATA_DIP * math.cos(dipA), M.STRATA_DIP * math.sin(dipA)
	local scache = {}
	local SROW = { {}, {}, {}, {} } -- (one row of the beds' smooth inputs, reused)
	local function strataNoise(jt) -- per 16 m row: fold (m), facies field
		local rr = scache[jt]
		if rr then return rr end
		rr = {}
		local y = jt * 16
		for it = 0, floor((Wf - 1) / 4) + 2 do
			local x = it * 16
			rr[2 * it + 1] = M.STRATA_FOLD * sn(x / M.STRATA_FOLD_WL + 3.3, y / M.STRATA_FOLD_WL - 8.1)
			rr[2 * it + 2] = sn(x / M.STRATA_FACIES_WL - 21.7, y / M.STRATA_FACIES_WL + 4.4)
		end
		scache[jt] = rr
		scache[jt - 3] = nil
		return rr
	end
	local SF, Z0 = M.STRATA_FROM, M.STRATA_TO
	-- coarse rows whose cubic reads any roughness; rows of plain, floodplain or sea get no detail and are skipped
	local roughRow = {}
	for jc = 0, hcN - 1 do
		local any = false
		for jj = max(0, jc - 1), min(hcN - 1, jc + 2) do
			for ic = 0, wc - 1 do
				if rough[jj * wc + ic + 1] > 0 then any = true break end
			end
			if any then break end
		end
		roughRow[jc] = any
	end

	-- guarded squares: all 16 coarse nodes the cubic reads are land. Squares near a shore are left alone, so
	-- shorelines follow the smooth interpolation instead of the coarse cell edges.
	local landSq = {}
	for jc = 0, hcN - 2 do
		for ic = 0, wc - 2 do
			local all = true
			for jj = max(0, jc - 1), min(hcN - 1, jc + 2) do
				for ii = max(0, ic - 1), min(wc - 1, ic + 2) do
					if kind[jj * wc + ii + 1] ~= 0 then all = false break end
				end
				if not all then break end
			end
			landSq[jc * wc + ic + 1] = all
		end
		if ctx then ctx.tick() end
	end

	local T = M.TILE
	local t1 = noise.tile(noise.derive(seed, "detail1"), T, 64, 5, 0.55, ctx)
	local t2 = noise.tile(noise.derive(seed, "detail2"), T, 32, 4, 0.5, ctx)
	local i1, i2, sqCol = {}, {}, {}
	for i = 0, Wf - 1 do
		i1[i] = i % T + 1
		i2[i] = floor(i * 0.75) % T + 1 -- second texture at 4/3 scale: combined repeat ~4 km
		sqCol[i] = min(col0[i], wc - 2) + 1
	end
	local amp = M.DETAIL_AMP[settings.relief] * min(1.5, preset.relief) * (settings.tune and settings.tune.detail or 1)
	local from, span = M.DETAIL_FROM, M.DETAIL_FULL - M.DETAIL_FROM
	local guard = M.GUARD

	-- erosion texture (gullies.lua) on its own 16 m grid, read with the same cubic weights per 4 m node
	local gf = gullies.new(hc, rough, g, settings, seed, Wf, Hf, ctx)
	local RT, GW0, GW1, GW2, GW3, gcol0, gcolPh, gcol = 1, {}, {}, {}, {}, {}, {}, {}
	if gf then
		RT = gf.RT
		for ph = 0, RT - 1 do
			GW0[ph], GW1[ph], GW2[ph], GW3[ph] = catmull(ph / RT)
		end
		for i = 0, Wf - 1 do
			gcol0[i], gcolPh[i] = floor(i / RT), i % RT
		end
	end
	local gw = gf and gf.w or 0

	-- pass 2: columns, detail, puddle guard
	local H = {}
	-- wall heights on a 16 m grid (for the talus below the walls; nil without walls)
	local WH, w16 = nil, floor((Wf - 1) / 4) + 1
	if tmpS and tmpK then WH = {} end
	for j = 0, Hf - 1 do
		local jc, ph = floor(j / R), j % R
		local r0 = (jc > 0 and jc - 1 or 0) * Wf + 1
		local r1 = jc * Wf + 1
		local r2 = (jc + 1 < hcN and jc + 1 or hcN - 1) * Wf + 1
		local r3 = (jc + 2 < hcN and jc + 2 or hcN - 1) * Wf + 1
		local w0, w1, w2, w3 = W0[ph], W1[ph], W2[ph], W3[ph]
		local tj1 = (j % T) * T
		local tj2 = (floor(j * 0.75) % T) * T
		local sqRow = (jc < hcN - 1 and jc or hcN - 2) * wc
		local out = j * Wf + 1
		local useC = roughRow[jc]
		-- this row's erosion texture, interpolated along y at the texture's x spacing (cubic in x per node below)
		local useG = false
		if gf and useC then
			local jt, pt = floor(j / RT), j % RT
			local ra, rb = gf:row(jt > 0 and jt - 1 or 0), gf:row(jt)
			local rc, rd = gf:row(jt + 1), gf:row(jt + 2)
			local a0, a1, a2, a3 = GW0[pt], GW1[pt], GW2[pt], GW3[pt]
			for it = 1, gw do
				local gv = a0 * ra[it] + a1 * rb[it] + a2 * rc[it] + a3 * rd[it]
				gcol[it - 1] = gv
				if gv ~= 0 then useG = true end
			end
		end
		local useS = tmpS and tmpK and stepRow[jc]
		local useT = tmpT ~= nil
		-- the beds' smooth inputs (strength, offset, facies, slope) every 16 m along the row, read linearly in between:
		-- evaluating the cubics per 4 m node cost a third of the beds' time; the bed boundaries stay per node and sharp
		local ST, OF, FA, SB
		if useT then
			local jt = floor(j / 4)
			local tA, tB = strataNoise(jt), strataNoise(jt + 1)
			local fy = (j % 4) / 4
			ST, OF, FA, SB = SROW[1], SROW[2], SROW[3], SROW[4]
			for it = 0, floor((Wf - 1) / 4) + 1 do
				local i = min(Wf - 1, it * 4)
				local p = 2 * floor(i / 4) + 1
				local fx = (i % 4) / 4
				ST[it] = w0 * tmpT[r0 + i] + w1 * tmpT[r1 + i] + w2 * tmpT[r2 + i] + w3 * tmpT[r3 + i]
				local fold = (tA[p] * (1 - fx) + tA[p + 2] * fx) * (1 - fy) + (tB[p] * (1 - fx) + tB[p + 2] * fx) * fy
				FA[it] = (tA[p + 1] * (1 - fx) + tA[p + 3] * fx) * (1 - fy) + (tB[p + 1] * (1 - fx) + tB[p + 3] * fx) * fy
				-- the beds' offset: folded up near the crest, flat in the foreland (geology phi), plus a slow wave
				OF[it] = fold + (tmpP and (w0 * tmpP[r0 + i] + w1 * tmpP[r1 + i] + w2 * tmpP[r2 + i] + w3 * tmpP[r3 + i])
					or (i * 4 * sdx + j * 4 * sdy))
				SB[it] = tmpTS and max(0.03, w0 * tmpTS[r0 + i] + w1 * tmpTS[r1 + i] + w2 * tmpTS[r2 + i] + w3 * tmpTS[r3 + i]) or 0.03
			end
		end
		local jcw = jc * wc + 1
		-- the wall's noise (wobble, height) on a 16 m grid, two rows kept and read bilinearly: the noise per 4 m node cost
		-- most of the wall time
		local nA, nB, fy16
		if useS then
			local jt = floor(j / 4)
			nA, nB, fy16 = wallNoise(jt), wallNoise(jt + 1), (j % 4) / 4
		end
		for i = 0, Wf - 1 do
			local v = w0 * tmp[r0 + i] + w1 * tmp[r1 + i] + w2 * tmp[r2 + i] + w3 * tmp[r3 + i]
			if useT and v > stepFrom then
				local it, fx = floor(i / 4), (i % 4) / 4
				local st = ST[it] + (ST[it + 1] - ST[it]) * fx
				if st > 0.01 then
					local fac = FA[it] + (FA[it + 1] - FA[it]) * fx
					local off = OF[it] + (OF[it + 1] - OF[it]) * fx
					local u = v + off
					if u > SF and u < Z0 - 1 then
						local b = beds[bedAt[floor(u - SF)]]
						if b.z1 <= u and beds[b.id + 1] then b = beds[b.id + 1] end
						-- the pair: a hard bed and the bed below it (the wall stands on the softer bed's band)
						local hb, lb
						if b.hard > 0 then hb, lb = b, beds[b.id - 1] else hb, lb = beds[b.id + 1], b end
						if hb and lb and hb.hard > 0 and lb.hard == 0 then
							-- facies: the bed is hard only where its own noise says so (walls end along their run)
							local hf = hb.hard * min(1, max(0, (fac + M.STRATA_FACIES - 0.35 * ((hb.id * 0.618) % 1)) * 3))
							if hf > 0 then
								local z0, z1, z2 = lb.z0, lb.z1, hb.z1
								-- the wall rises at STRATA_WALL (an absolute slope: walls stand on gentle hillsides too); the soft
								-- band below takes the rest of the pair's run. hf 0: unchanged (no seam)
								local sb = SB[it] + (SB[it + 1] - SB[it]) * fx
								local fw = min(0.95, ((z2 - z1) / M.STRATA_WALL) / ((z2 - z0) / sb)) -- the wall's share of the run
								local fs0 = (z1 - z0) / (z2 - z0) -- the soft bed's share now
								local fs = fs0 + (1 - fw - fs0) * hf
								local t = (u - z0) / (z2 - z0) -- position along the pair, as the hillside has it now
								local ul
								if t < fs then ul = z0 + (z1 - z0) * t / fs else ul = z1 + (z2 - z1) * (t - fs) / (1 - fs) end
								v = v + min(1, st) * (ul - u)
							end
						end
					end
				end
			end
			if useS and v > stepFrom and stepCell[jcw + col0[i]] then
				local sv = w0 * tmpS[r0 + i] + w1 * tmpS[r1 + i] + w2 * tmpS[r2 + i] + w3 * tmpS[r3 + i]
				if sv > 0.01 then
					local kv = w0 * tmpK[r0 + i] + w1 * tmpK[r1 + i] + w2 * tmpK[r2 + i] + w3 * tmpK[r3 + i]
					-- the wall (inline: a function call per node cost seconds)
					local it, fx = floor(i / 4), (i % 4) / 4
					local p = 2 * it + 1
					local e = kv - WK + ((nA[p] * (1 - fx) + nA[p + 2] * fx) * (1 - fy16) + (nB[p] * (1 - fx) + nB[p + 2] * fx) * fy16)
					if e > -M.WALL_EDGE and e <= WB then -- (below -WALL_EDGE the wall adds nothing)
						local q = (e + M.WALL_EDGE) / (2 * M.WALL_EDGE)
						q = q < 0 and 0 or (q > 1 and 1 or q)
						local hn = (nA[p + 1] * (1 - fx) + nA[p + 3] * fx) * (1 - fy16) + (nB[p + 1] * (1 - fx) + nB[p + 3] * fx) * fy16
						local back = e > 0 and 1 - (e / WB) * (e / WB) or 1
						local f = min(1, sv)
						local hgt = M.WALL_H * (0.55 + 0.45 * hn)
						v = v + f * hgt * q * q * (3 - 2 * q) * back
						-- the wall's face (not the raised ground behind it): the scree sources
						if q > 0 and q < 1 and f * hgt > 5 then
							local qq = floor(j / 4) * w16 + floor(i / 4) + 1
							if f * hgt > (WH[qq] or 0) then WH[qq] = f * hgt end
						end
					end
				end
			end
			if v > from then
				if useC then
					local c = w0 * tmpC[r0 + i] + w1 * tmpC[r1 + i] + w2 * tmpC[r2 + i] + w3 * tmpC[r3 + i]
					if c > 0.01 then
						local a = v - from
						local ramp = (a < span) and a / span or 1
						local dv = amp * ramp * c * (t1[tj1 + i1[i]] + 0.5 * t2[tj2 + i2[i]])
						if useG then
							local it, px = gcol0[i], gcolPh[i]
							local gv = ramp * (GW0[px] * gcol[it > 0 and it - 1 or 0] + GW1[px] * gcol[it]
								+ GW2[px] * gcol[it + 1] + GW3[px] * gcol[it + 2])
							-- gullies never cut low ground down towards the water line (no puddles on valley sides)
							if gv < -0.5 * a then gv = -0.5 * a end
							dv = dv + gv
						end
						v = v + dv
						-- land above +3 m stays land: with Surface detail and Erosion at 200 % on Mountainous the detail
						-- reached -36 m and dug sea-level puddles into 15-25 m lowland (offline settings test, 2026-10-08). A
						-- floor rather than a proportional limit, so designed maps (which never get this low) stay
						-- identical (offline regression test)
						if v < M.DETAIL_FLOOR then v = M.DETAIL_FLOOR end
					end
				end
			elseif v < guard and landSq[sqRow + sqCol[i]] then
				v = guard
			end
			H[out + i] = v
		end
		if ctx then
			ctx.tick()
			if ctx.progress and j % 64 == 0 then ctx.progress(j / Hf) end
		end
	end
	return H, WH and { h = WH, w = w16, hgt = floor((Hf - 1) / 4) + 1 } or nil
end

-- Carve the river courses. Points closer than a width-dependent step are skipped (the chord error of the
-- meander curves stays under a metre), so wide rivers cost little. A path may allow a longer step (p.step, up to 0.6 x
-- its width: Sea Strait's shipping lane, hundreds of metres wide and gently curved). The frame budget is ticked by the work done (cells
-- visited), not every 64 segments: the lane's wide segments held the Studio window for 64-100 ms (review round 3).
function M.carve(H, Wf, Hf, paths, ctx)
	local work = 0
	for _, p in ipairs(paths) do
		local x, y, wd, fp = p.x, p.y, p.w, p.fp
		local n = #x
		-- where the course runs on into water that is already there (the sea shelf, a lake, an estuary), its bed
		-- follows that bottom instead of cutting a trench into it; ship reaches keep at least SHIP_BED metres
		local dp = {}
		for i = 1, n do
			local ii = min(Wf - 1, max(0, floor(x[i] / 4 + 0.5)))
			local jj = min(Hf - 1, max(0, floor(y[i] / 4 + 0.5)))
			local h0 = H[jj * Wf + ii + 1]
			local d = p.d[i]
			if h0 < 0 then d = min(d, max(-h0 + 0.3, (p.ship and p.ship[i]) and M.SHIP_BED or 1.2)) end
			dp[i] = d
		end
		local sel = { 1 }
		local acc = 0
		for i = 2, n do
			local dx, dy = x[i] - x[i - 1], y[i] - y[i - 1]
			acc = acc + sqrt(dx * dx + dy * dy)
			if acc >= max(8, min(p.step or 40, wd[i] * (p.step and 0.6 or 0.25))) or i == n then
				sel[#sel + 1] = i
				acc = 0
			end
		end
		for s = 1, #sel - 1 do
			if ctx and work > 120000 then ctx.tick(); work = 0 end
			local a, b = sel[s], sel[s + 1]
			local ax, ay, bx, by = x[a], y[a], x[b], y[b]
			local wa, wb, da, db = wd[a], wd[b], dp[a], dp[b]
			local reach = max(wa, wb) * 0.5 + 4 * (max(fp[a], fp[b]) + 0.5)
			local i0 = max(0, floor((min(ax, bx) - reach) / 4))
			local i1 = min(Wf - 1, ceil((max(ax, bx) + reach) / 4))
			local j0 = max(0, floor((min(ay, by) - reach) / 4))
			local j1 = min(Hf - 1, ceil((max(ay, by) + reach) / 4))
			work = work + (i1 - i0 + 1) * (j1 - j0 + 1)
			local vx, vy = bx - ax, by - ay
			local L2 = vx * vx + vy * vy
			if L2 < 1e-9 then L2 = 1e-9 end
			for j = j0, j1 do
				local py = j * 4
				local row = j * Wf + 1
				for i = i0, i1 do
					local px = i * 4
					local t = ((px - ax) * vx + (py - ay) * vy) / L2
					if t < 0 then t = 0 elseif t > 1 then t = 1 end
					local qx, qy = ax + t * vx - px, ay + t * vy - py
					local dist = sqrt(qx * qx + qy * qy)
					if dist < reach then
						local half = (wa + (wb - wa) * t) * 0.5
						local prof = (dist - half) * 0.25
						local depth = da + (db - da) * t
						if prof < -depth then prof = -depth end
						local k = row + i
						if prof < H[k] then H[k] = prof end
					end
				end
			end
		end
		if ctx then ctx.tick() end
	end
end

--[[ Talus below the rock walls (TALUS; pipeline after upsample, before the rivers are carved). Rock falling from a wall
  piles up at its foot as a cone at the angle of repose (TALUS_SLOPE, ~33 degrees). On a 16 m grid: every cell with a
  wall is a source at the height of the wall's foot (the lowest cell around it) plus a share TALUS_TOP x strength of
  the wall's height; the talus surface falls from the sources at TALUS_SLOPE (an upper envelope of cones, two sweeps
  each way). Where it lies above the ground it is added, so it only fills the foot of a wall and the hollows below;
  ground steeper than the cone, and everything above the wall's foot, is untouched. Only raises (no puddles). ]]
M.TALUS_SLOPE = 0.62 -- m/m: angle of repose
M.TALUS_MAX = 25     -- metres: thickest scree (times the strength)
M.TALUS_TOP = 0.5    -- share of the wall's height the talus reaches up the wall (times the strength)
function M.talus(H, Wf, Hf, walls, strength, ctx)
	if not walls or strength <= 0 then return end
	local WH, w, h = walls.h, walls.w, walls.hgt
	local n = w * h
	local function at(i, j) return H[min(Hf - 1, j * 4) * Wf + min(Wf - 1, i * 4) + 1] end
	local T, any = {}, false
	local ninf = -math.huge
	for k = 1, n do T[k] = ninf end
	for k, wh in pairs(WH) do
		local i, j = (k - 1) % w, floor((k - 1) / w)
		local lo = math.huge
		for dj = -1, 1 do
			for di = -1, 1 do
				local ii, jj = i + di, j + dj
				if ii >= 0 and ii < w and jj >= 0 and jj < h then lo = min(lo, at(ii, jj)) end
			end
		end
		T[k] = lo + M.TALUS_TOP * min(2, strength) * wh
		any = true
	end
	if not any then return end
	local d1, d2 = M.TALUS_SLOPE * 16, M.TALUS_SLOPE * 16 * 1.41421356
	-- scree only comes to rest where the ground is gentler than its own slope, and only on the ground below its wall:
	-- the cones do not spread over steeper ground (it buried whole steep faces in flat planes) nor on through ground
	-- they lie below (through ridges); its thickness is capped
	local j0, j1 = h, -1
	for k in pairs(WH) do local j = floor((k - 1) / w); j0, j1 = min(j0, j), max(j1, j) end
	local reach = floor(400 / 16)
	j0, j1 = max(0, j0 - reach), min(h - 1, j1 + reach)
	local G, ok = {}, {}
	-- the ground on the 16 m grid, one row beyond the band each way (the slope below reads it; at() per read cost seconds)
	local ga, gb = max(0, j0 - 1), min(h - 1, j1 + 1)
	for j = ga, gb do
		local row = min(Hf - 1, j * 4) * Wf + 1
		for i = 0, w - 1 do G[j * w + i + 1] = H[row + min(Wf - 1, i * 4)] end
	end
	for k = j0 * w + 1, (j1 + 1) * w do
		local i, j = (k - 1) % w, floor((k - 1) / w)
		local gx = (G[k + (i < w - 1 and 1 or 0)] - G[k - (i > 0 and 1 or 0)]) / 32
		local gy = (G[k + (j < h - 1 and w or 0)] - G[k - (j > 0 and w or 0)]) / 32
		local sl = sqrt(gx * gx + gy * gy)
		-- how much scree stays here: none on ground steeper than its own slope
		local t = (sl - 0.7 * M.TALUS_SLOPE) / (0.3 * M.TALUS_SLOPE)
		t = t < 0 and 0 or (t > 1 and 1 or t)
		ok[k] = 1 - t * t * (3 - 2 * t)
	end
	for _ = 1, 2 do
		for j = j0, j1 do
			for i = 0, w - 1 do
				local k = j * w + i + 1
				local v = T[k]
				if i > 0 and T[k - 1] - d1 > v then v = T[k - 1] - d1 end
				if j > j0 then
					if T[k - w] - d1 > v then v = T[k - w] - d1 end
					if i > 0 and T[k - w - 1] - d2 > v then v = T[k - w - 1] - d2 end
					if i < w - 1 and T[k - w + 1] - d2 > v then v = T[k - w + 1] - d2 end
				end
				if WH[k] == nil and v < G[k] - 30 then v = ninf end
				T[k] = v
			end
			if ctx then ctx.tick() end
		end
		for j = j1, j0, -1 do
			for i = w - 1, 0, -1 do
				local k = j * w + i + 1
				local v = T[k]
				if i < w - 1 and T[k + 1] - d1 > v then v = T[k + 1] - d1 end
				if j < j1 then
					if T[k + w] - d1 > v then v = T[k + w] - d1 end
					if i < w - 1 and T[k + w + 1] - d2 > v then v = T[k + w + 1] - d2 end
					if i > 0 and T[k + w - 1] - d2 > v then v = T[k + w - 1] - d2 end
				end
				if WH[k] == nil and v < G[k] - 30 then v = ninf end
				T[k] = v
			end
			if ctx then ctx.tick() end
		end
	end
	-- smooth the cone surface and the rest mask (16 m sources and single-node samples drew blocks and steps)
	-- cells under a cone (dilated by the blur's reach below): only their 4 m nodes are visited at the end
	local cone = {}
	for j = j0, j1 do
		for i = 0, w - 1 do
			local k = j * w + i + 1
			if T[k] > G[k] - 25 then
				for jj = max(j0, j - 3), min(j1, j + 3) do
					for ii = max(0, i - 3), min(w - 1, i + 3) do cone[jj * w + ii + 1] = true end
				end
			end
		end
	end
	for k = j0 * w + 1, (j1 + 1) * w do if T[k] == ninf then T[k] = G[k] - 30 end end
	local function blur3(a) -- 3 x 3 box, separable, over the rows j0 .. j1
		local b = {}
		for j = j0, j1 do
			local r = j * w
			for i = 0, w - 1 do
				local l, m, q = a[r + (i > 0 and i or 1)], a[r + i + 1], a[r + (i < w - 1 and i + 2 or w)]
				b[r + i + 1] = (l + m + q) / 3
			end
		end
		for j = j0, j1 do
			local r = j * w
			local up, dn = (j > j0 and j - 1 or j) * w, (j < j1 and j + 1 or j) * w
			for i = 1, w do a[r + i] = (b[up + i] + b[r + i] + b[dn + i]) / 3 end
		end
		if ctx then ctx.tick() end
	end
	for _ = 1, 2 do blur3(T); blur3(ok) end
	-- add it at 4 m (bilinear), only where it lies above the ground, at most TALUS_MAX thick
	local cap = M.TALUS_MAX * min(2, strength)
	for jt = j0, j1 do
		local ja = min(jt + 1, h - 1)
		for it = 0, w - 1 do
			local ka = jt * w + it + 1
			if cone[ka] then
				local ib = min(it + 1, w - 1)
				local kb, kc, kd = jt * w + ib + 1, ja * w + it + 1, ja * w + ib + 1
				local a, b, c, d = T[ka], T[kb], T[kc], T[kd]
				local oa, ob, oc, od = ok[ka], ok[kb], ok[kc], ok[kd]
				if c == nil then c, d, oc, od = a, b, oa, ob end
				for j = jt * 4, min(Hf - 1, jt * 4 + 3) do
					local fy = (j - jt * 4) / 4
					local row = j * Wf + 1
					for i = it * 4, min(Wf - 1, it * 4 + 3) do
						local fx = (i - it * 4) / 4
						local t = (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy
						local k = row + i
						if t > H[k] then
							local o = (oa * (1 - fx) + ob * fx) * (1 - fy) + (oc * (1 - fx) + od * fx) * fy
							-- thickness grows smoothly towards the cap (no flat-topped aprons)
							H[k] = H[k] + o * cap * (1 - math.exp(-(t - H[k]) / cap))
						end
					end
				end
			end
		end
		if ctx then ctx.tick() end
	end
end

return M
