--[[
rockerosion.lua - erosion of steep rock by running water and rockfall, simulated locally (pure Lua 5.2). PROTOTYPE

WHY (owner 2026-11-30)
  Real rock walls get their structure from water: it gathers in the smallest dip, wears it deeper, which gathers more
  water, so a few couloirs eat into the wall, branch upwards and leave pillars and towers between them. The gully
  texture (gullies.lua) only follows the slope and is spread evenly; it does not focus.

HOW
  Only on steep rock: the map is cut into TILE x TILE metre tiles; a tile is worked when the coarse rock mask (landform
  strata strength x hardness) reaches it. Per tile, on a CELL metre grid with a MARGIN all round (held fixed, so tiles
  join up):
    ITER times:  water: every cell gets rain, passes it on to its lower neighbours (in proportion to drop^FLOW_EXP:
                 nearly all to the steepest, so channels focus), from the highest cell down (order re-sorted every
                 few passes);
                 water erosion: lowered by K x sqrt(area) x slope x softness, never below the cell it drains to (no
                 hollows);
                 rockfall: where a cell stands above a neighbour by more than the rock's critical slope (hard rock
                 steeper), the excess slides half down: walls retreat, debris piles at their foot.
  The change (8 m) is added to the 4 m heights bilinearly, faded out over the margin.
  Softness: 1 - hardness (geology), plus a pattern of joints (thin weak lines) that the couloirs follow.

USE (pipeline, after detail.upsample, before detail.talus)
  rockerosion.run(H, Wf, Hf, mask, Kc, g, settings, seed, ctx, win)
]]

local grid = require "ultimate_terrain_generator::/scripts/ultimate_terrain_generator/core/grid.lua"
local noise = require "ultimate_terrain_generator::/scripts/ultimate_terrain_generator/core/noise.lua"

local M = {}

local floor, sqrt, max, min, abs = math.floor, math.sqrt, math.max, math.min, math.abs

M.TILE = 512        -- metres: tile interior
M.MARGIN = 64       -- metres: fixed border around each tile (blended out)
M.CELL = 8          -- metres: simulation grid
M.ITER = 6          -- passes (10 until 2026-11-30: 6 give the same picture at 60 % of the time)
M.RESORT = 4        -- re-sort the cells by height every this many passes
M.FLOW_EXP = 4      -- flow split: drop^4 (fixed in the code; higher: water keeps to the steepest way)
M.K = 0.1           -- water erosion per pass: K x sqrt(area in cells) x slope x softness (metres)
M.CRIT_HARD = 1.8   -- critical slope of hard rock (61 degrees): steeper walls shed rock
M.CRIT_SOFT = 0.8   -- ... of soft rock (39 degrees)
M.MASK = 0.5  
M.TILE_K = 0.62     -- hardness a tile's samples need
M.TILE_SHARE = 0.5  -- share of a tile's samples on steep hard rock
M.JOINT_WL = 70     -- metres: spacing of the joints
M.JOINT = 0.5       -- extra softness on a joint

local smoothstep = grid.smoothstep

-- H: 4 m heights (flat, Wf x Hf), mask/Kc: coarse arrays (g.w x g.h), win: optional window { i0, i1, j0, j1 } (4 m)
function M.run(H, Wf, Hf, mask, Kc, g, settings, seed, ctx, win)
	local strength = (settings.tune and settings.tune.rockErosion) or 1
	if strength <= 0 or not mask or not Kc then return end
	local wc, hc, cellC = g.w, g.h, g.cell
	local C, T, MG = M.CELL, M.TILE, M.MARGIN
	local R = C / 4 -- 4 m nodes per cell
	local nT = (T + 2 * MG) / C -- cells per tile side
	local jn = noise.perlin(noise.derive(seed, "joints"))
	local wi0, wi1, wj0, wj1 = 0, Wf - 1, 0, Hf - 1
	if win then wi0, wi1, wj0, wj1 = win[1], win[2], win[3], win[4] end
	local function coarse(arr, x, y)
		local fx, fy = x / cellC, y / cellC
		local ic, jc = min(floor(fx), wc - 2), min(floor(fy), hc - 2)
		local tx, ty = min(1, fx - ic), min(1, fy - jc)
		local k = jc * wc + ic + 1
		return (arr[k] * (1 - tx) + arr[k + 1] * tx) * (1 - ty) + (arr[k + wc] * (1 - tx) + arr[k + wc + 1] * tx) * ty
	end
	local function hAt(x, y) -- 4 m height, average of the R x R block at (x, y)
		local i0, j0 = floor(x / 4), floor(y / 4)
		local s, c = 0, 0
		for j = j0, j0 + R - 1 do
			if j >= wj0 and j <= wj1 then
				local row = j * Wf + 1
				for i = i0, i0 + R - 1 do
					if i >= wi0 and i <= wi1 then
						local v = H[row + i]
						if v then s = s + v; c = c + 1 end
					end
				end
			end
		end
		return c > 0 and s / c or nil
	end
	local DX = { 1, -1, 0, 0, 1, 1, -1, -1 }
	local DY = { 0, 0, 1, -1, 1, -1, 1, -1 }
	local DL = { 1, 1, 1, 1, 1.41421356, 1.41421356, 1.41421356, 1.41421356 }
	local INV, WT, NB = {}, {}, {}
	for d = 1, 8 do INV[d] = 1 / (DL[d] * M.CELL); WT[d], NB[d] = 0, 0 end
	local mapW, mapH = (Wf - 1) * 4, (Hf - 1) * 4
	local tx0, tx1, ty0, ty1 = 0, floor(mapW / T), 0, floor(mapH / T)
	if win then
		tx0, tx1 = floor(win[1] * 4 / T), floor(win[2] * 4 / T)
		ty0, ty1 = floor(win[3] * 4 / T), floor(win[4] * 4 / T)
	end
	local tiles = 0
	for ty = ty0, ty1 do
		for tx = tx0, tx1 do
			-- is this tile mostly steep hard rock? (share of 5 x 5 samples with steep ground and hard rock)
			local x0, y0 = tx * T, ty * T
			local hits = 0
			for sy = 0, 4 do
				for sx = 0, 4 do
					local x, y = min(mapW, x0 + sx * T / 4), min(mapH, y0 + sy * T / 4)
					if coarse(mask, x, y) >= M.MASK and coarse(Kc, x, y) >= M.TILE_K then hits = hits + 1 end
				end
			end
			local mm = hits / 25 >= M.TILE_SHARE and M.MASK or 0
			if mm >= M.MASK then
				tiles = tiles + 1
				-- the tile's grid
				local bx, by = x0 - MG, y0 - MG
				local Z, Z0, S, A, fixed = {}, {}, {}, {}, {}
				local n = nT * nT
				local ok = true
				for cj = 0, nT - 1 do
					for ci = 0, nT - 1 do
						local k = cj * nT + ci + 1
						local x, y = bx + ci * C, by + cj * C
						local z = (x >= 0 and y >= 0 and x <= mapW - C and y <= mapH - C) and hAt(x, y) or nil
						if z == nil then z = -1e9 end
						Z[k], Z0[k] = z, z
						local edge = min(ci, cj, nT - 1 - ci, nT - 1 - cj) * C
						fixed[k] = edge < MG or z < 20 -- (also cells off the map or outside the window: z = -1e9)
						if not fixed[k] then
							local kh = coarse(Kc, x, y)
							-- joints: thin weak lines (ridged noise) the couloirs follow
							local jv = 1 - abs(jn(x / M.JOINT_WL, y / M.JOINT_WL))
							jv = jv * jv * jv * jv
							-- fades in over a margin's width inside the fixed border (tiles join without seams)
							S[k] = max(0.05, min(1.5, (1 - kh) + M.JOINT * jv)) * smoothstep(0.3, 0.8, coarse(mask, x, y))
								* smoothstep(MG, 2 * MG, edge)
						else
							S[k] = 0
						end
					end
				end
				-- passes
				local order = {}
				for k = 1, n do order[k] = k end
				local function byHeight(a, b) return Z[a] > Z[b] end
				local Kw = M.K * strength * 40 / M.ITER -- the same total wear with fewer passes
				local FE = M.FLOW_EXP
				local recv, rslope = {}, {}
				for it = 1, M.ITER do
					if it == 1 then table.sort(order, byHeight) end -- once: the order barely changes over the passes
					for k = 1, n do A[k] = 1 end
					-- water: highest first, split to lower neighbours by drop^FLOW_EXP; remember the steepest receiver
					for q = 1, n do
						local k = order[q]
						local z = Z[k]
						if z > -1e8 then
							local ci, cj = (k - 1) % nT, floor((k - 1) / nT)
							local wsum, best, bs = 0, 0, 0
							for d = 1, 8 do
								WT[d] = 0
								local ii, jj = ci + DX[d], cj + DY[d]
								if ii >= 0 and ii < nT and jj >= 0 and jj < nT then
									local kk = jj * nT + ii + 1
									local zz = Z[kk]
									local dz = (z - zz) * INV[d]
									if dz > 0 and zz > -1e8 then
										local wv = dz * dz
										wv = wv * wv -- dz^4 (FLOW_EXP 4) without pow
										WT[d], NB[d] = wv, kk
										wsum = wsum + wv
										if dz > bs then bs, best = dz, kk end
									end
								end
							end
							recv[k], rslope[k] = best, bs
							if wsum > 0 then
								local a = A[k] / wsum
								for d = 1, 8 do
									local wv = WT[d]
									if wv > 0 then A[NB[d]] = A[NB[d]] + a * wv end
								end
							end
						end
					end
					-- water erosion (never below the receiver)
					for k = 1, n do
						if not fixed[k] and S[k] > 0 and recv[k] and recv[k] > 0 then
							local dz = Kw * sqrt(A[k]) * rslope[k] * S[k]
							local floorZ = Z[recv[k]] + 0.05
							if Z[k] - dz < floorZ then dz = max(0, Z[k] - floorZ) end
							Z[k] = Z[k] - dz
						end
					end
					-- rockfall: excess over the critical slope slides half down to the steepest lower neighbour
					for q = 1, n do
						local k = order[q]
						if not fixed[k] and S[k] > 0 then
							local r = recv[k]
							if r and r > 0 then
								local ci, cj = (k - 1) % nT, floor((k - 1) / nT)
								local ri, rj = (r - 1) % nT, floor((r - 1) / nT)
								local dist = ((ri ~= ci and rj ~= cj) and 1.41421356 or 1) * C
								local crit = M.CRIT_HARD + (M.CRIT_SOFT - M.CRIT_HARD) * min(1, S[k])
								local ex = (Z[k] - Z[r]) - crit * dist
								if ex > 0 then
									local m = 0.5 * ex
									Z[k] = Z[k] - m * 0.5
									if not fixed[r] then Z[r] = Z[r] + m * 0.5 end
								end
							end
						end
					end
				end
				-- no hollows (puddles): priority flood from the fixed border, every free cell at least a little above the
				-- cell it was reached from
				do
					local heap, hn, done = {}, 0, {}
					local function push(k)
						hn = hn + 1
						local i = hn
						heap[i] = k
						while i > 1 do
							local p = floor(i / 2)
							if Z[heap[p]] <= Z[heap[i]] then break end
							heap[p], heap[i] = heap[i], heap[p]
							i = p
						end
					end
					local function pop()
						local top = heap[1]
						heap[1] = heap[hn]
						heap[hn] = nil
						hn = hn - 1
						local i = 1
						while true do
							local l, r, m = 2 * i, 2 * i + 1, i
							if l <= hn and Z[heap[l]] < Z[heap[m]] then m = l end
							if r <= hn and Z[heap[r]] < Z[heap[m]] then m = r end
							if m == i then break end
							heap[m], heap[i] = heap[i], heap[m]
							i = m
						end
						return top
					end
					for k = 1, n do
						if fixed[k] or Z[k] <= -1e8 then done[k] = true; if Z[k] > -1e8 then push(k) end end
					end
					while hn > 0 do
						local k = pop()
						local ci, cj = (k - 1) % nT, floor((k - 1) / nT)
						for d = 1, 8 do
							local ii, jj = ci + DX[d], cj + DY[d]
							if ii >= 0 and ii < nT and jj >= 0 and jj < nT then
								local kk = jj * nT + ii + 1
								if not done[kk] then
									done[kk] = true
									if Z[kk] < Z[k] + 0.02 then Z[kk] = Z[k] + 0.02 end
									push(kk)
								end
							end
						end
					end
				end
				-- add the change to the 4 m heights, faded out over the margin
				for cj = 0, nT - 2 do
					for ci = 0, nT - 2 do
						local k = cj * nT + ci + 1
						local d00, d10, d01, d11 = Z[k] - Z0[k], Z[k + 1] - Z0[k + 1], Z[k + nT] - Z0[k + nT], Z[k + nT + 1] - Z0[k + nT + 1]
						if (d00 ~= 0 or d10 ~= 0 or d01 ~= 0 or d11 ~= 0) and Z0[k] > -1e8 and Z0[k + 1] > -1e8
							and Z0[k + nT] > -1e8 and Z0[k + nT + 1] > -1e8 then
							local x, y = bx + ci * C, by + cj * C
							for sj = 0, R - 1 do
								local j = floor(y / 4) + sj
								if j >= wj0 and j <= wj1 then
									local fy = sj / R
									local row = j * Wf + 1
									for si = 0, R - 1 do
										local i = floor(x / 4) + si
										if i >= wi0 and i <= wi1 and H[row + i] then
											local fx = si / R
											local d = (d00 * (1 - fx) + d10 * fx) * (1 - fy) + (d01 * (1 - fx) + d11 * fx) * fy
											-- fade at the tile margin (cells there are fixed, the change goes to 0 anyway)
											H[row + i] = H[row + i] + d
										end
									end
								end
							end
						end
					end
				end
				if ctx then ctx.tick() end
			end
		end
	end
	M.lastTiles = tiles
	return tiles
end

return M
