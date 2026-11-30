--[[
passes.lua - graded profiles for the corridors a map type promises (mountain passes) (pure Lua 5.2).

WHY
  A map type that promises passes must deliver crossings a railway can climb (playability target: at Gentle
  relief usually under about 2.5 %; steeper on hard maps, which are allowed). A lower notch in the uplift
  alone is not enough: stream-power valleys are steep near their heads, so the crest stays a wall.

HOW
  The map type draws each pass as a winding valley axis from the foot of the range on one side to the foot on the
  other (shapes.lua; its drainage notch follows the same axis). M.profile samples the terrain along the axis (the
  lowest ground across the floor's width) and limits it to grade G in both directions: the lower envelope
  z(s) = min over s' of h(s') + G * |s - s'|. That
  only lowers, so the axis becomes a valley floor rising gently from both feet to a col. landform.lua then lets
  the hillsides rise from this floor exactly as from any valley (no cut, no walls), so the pass reads as two
  valleys meeting at a broad saddle.
  TARGET[relief]: gentle maps get railway grades, mountainous maps steeper ones (difficult maps are allowed).
]]

local grid = require "ultimate_terrain_generator::/scripts/ultimate_terrain_generator/core/grid.lua"

local M = {}

local sqrt, max, min, floor = math.sqrt, math.max, math.min, math.floor

M.TARGET = { 0.025, 0.0325, 0.04, 0.05, 0.06 } -- target grade per Relief (Gentle .. Mountainous), checked by report.lua
-- The floor is graded with a margin: on the final 4 m map the floor has about +-0.5 m of roughness
-- (interpolation, streams crossing it), which measured 15-20 % steeper over 100 m (seeds 1-4, every Relief).
M.MARGIN = 0.85
M.MAX_GRADE = 0.20 -- Pass height at 100 %: steepest grade the floor is allowed (natural passes)
M.VARY = 0.9 -- Pass height: grade along the pass from 0.3 x the target up to (0.3 + VARY) x, capped at STEEP_MAX
M.STEEP_MAX = 0.20 -- steepest grade of a pass road (owner 2026-11-30: natural passes, up to 20 %)
M.VARY_WL = 700 -- metres
M.TRACE_START = 150 -- Pass valleys: metres from the col where each side's trace starts
M.COL_SEARCH = 1500 -- Pass valleys: metres either side of the old axis searched for the lowest crossing of the crest
M.TRACE_SMOOTH = 3 -- nodes either side in the moving average of a traced route
M.HOLD = 5 -- metres above the water: the raised floor (Pass height) comes down to ground this low

-- Axis (x, y in local metres) resampled every `step` metres, with terrain heights h and the graded floor z <= h.
-- Water on the axis (a lake, a river) counts as bridged at `low` metres, so the floor does not dive into it.
-- window (metres, the floor's half-width; landform passes PASS_FLOOR / 2): h is the lowest ground across the axis within
-- +-window, not the ground on the axis. A side valley running beside the axis inside the floor's width otherwise stayed
-- below a floor graded on the axis, and the floor ran on its rim (steepest 100 m up to 4.5 % on the final map; Alpine
-- and Mountain Range, 16 km, 2026-10-11). Every pass since 2026-10-13 (owner, run 9, REVIEW B9: Mountain Range at Gentle
-- and Mountainous too; before, an opt-in per map type, Alpine, and the curved middle steps).
function M.profile(H, g, axis, G, step, low, window)
	local x, y = grid.resample(axis.x, axis.y, step)
	local n = #x
	local hs, z, ds = {}, {}, { 0 }
	for q = 1, n do
		local v = grid.sample(H, g.w, g.h, g.cell, x[q], y[q])
		local a, b = max(1, q - 1), min(n, q + 1)
		local dx, dy = x[b] - x[a], y[b] - y[a]
		local len = sqrt(dx * dx + dy * dy)
		if len > 0 then
			local nx, ny = -dy / len, dx / len
			for _, f in ipairs({ -1, -0.5, 0.5, 1 }) do
				v = min(v, grid.sample(H, g.w, g.h, g.cell, x[q] + nx * f * window, y[q] + ny * f * window))
			end
		end
		hs[q] = max(low, v)
		z[q] = hs[q]
		if q > 1 then
			local dx, dy = x[q] - x[q - 1], y[q] - y[q - 1]
			ds[q] = sqrt(dx * dx + dy * dy)
		end
	end
	for q = 2, n do z[q] = min(z[q], z[q - 1] + G * ds[q]) end
	for q = n - 1, 1, -1 do z[q] = min(z[q], z[q + 1] + G * ds[q + 1]) end
	local length = 0
	for q = 2, n do length = length + ds[q] end
	return { x = x, y = y, h = hs, z = z, grade = G, length = length }
end

-- Profiles of all corridors of a shape (window: the floor's half-width, see M.profile).
function M.build(H, g, corridors, relief, low, window, raise)
	local out = {}
	for _, axis in ipairs(corridors or {}) do
		if #axis.x > 1 then
			-- Pass height (raise > 0): a natural pass, not an engineered ramp: the floor follows the ground (the saddle
			-- between two valleys, rough and uneven) and is only kept below MAX_GRADE (20 % at 100 %), instead of being
			-- graded to the railway target. The cols lie where the (narrower, shallower) notch leaves them.
			local G = M.TARGET[relief]
			if raise and raise > 0 then G = G + (M.MAX_GRADE - G) * min(1, raise) end
			local p = M.profile(H, g, axis, G * M.MARGIN, max(8, g.cell * 0.5), low, window)
			p.target = G
			out[#out + 1] = p
		end
	end
	return out
end

-- Pass valleys: each pass route from its col down the drainage (f.recv) on both sides to the distance of the old
-- foot, smoothed (the D8 steps zig-zag). A side whose drainage turns back over the col or stops short keeps its half
-- of the old axis. With H, the col is the highest point of the old axis in those heights.
function M.trace(f, g, cols, corridors, H)
	local w, h, cell = g.w, g.h, g.cell
	local out = {}
	for idx, ax in ipairs(corridors) do
		local c, n = cols[idx], #ax.x
		if c and H and n > 2 then
			-- the col where the heights so far put it: the lowest crossing of the crest among lines parallel to the
			-- old axis (shifted up to COL_SEARCH sideways); each line crosses the crest at its highest point in the
			-- middle half. (The shape's crest line is only near it: a start beside the true saddle drains back over it,
			-- and the old axis can cross a massif's flank.)
			local ex, ey = ax.y[1] - ax.y[n], ax.x[n] - ax.x[1]
			local el = sqrt(ex * ex + ey * ey)
			ex, ey = ex / el, ey / el
			local lowest = math.huge
			for p = -M.COL_SEARCH, M.COL_SEARCH, g.cell do
				local top, tx, ty = -math.huge, nil, nil
				for q = floor(n / 4), floor(3 * n / 4) do
					local x, y = ax.x[q] + p * ex, ax.y[q] + p * ey
					local i, j = floor(x / g.cell + 0.5), floor(y / g.cell + 0.5)
					if i >= 0 and j >= 0 and i < g.w and j < g.h and H[j * g.w + i + 1] > top then
						top, tx, ty = H[j * g.w + i + 1], x, y
					end
				end
				if tx and top < lowest then lowest, c = top, { x = tx, y = ty } end
			end
		end
		if not c or n < 2 then out[idx] = ax else
			local dx, dy = ax.x[n] - ax.x[1], ax.y[n] - ax.y[1]
			local L = sqrt(dx * dx + dy * dy)
			dx, dy = dx / L, dy / L
			local halves = {}
			for sIdx, sg in ipairs({ -1, 1 }) do
				local fx, fy = (sg < 0) and ax.x[1] or ax.x[n], (sg < 0) and ax.y[1] or ax.y[n]
				local reach = sqrt((fx - c.x) ^ 2 + (fy - c.y) ^ 2)
				local i = floor((c.x + sg * dx * M.TRACE_START) / cell + 0.5)
				local j = floor((c.y + sg * dy * M.TRACE_START) / cell + 0.5)
				local pts, ok = {}, false
				local k = (i >= 0 and j >= 0 and i < w and j < h) and (j * w + i + 1) or 0
				for _ = 1, 4000 do
					if not k or k <= 0 then break end
					local x, y = ((k - 1) % w) * cell, floor((k - 1) / w) * cell
					if ((x - c.x) * dx + (y - c.y) * dy) * sg < -cell then break end -- turned back over the col
					pts[#pts + 1] = { x, y }
					if (x - c.x) ^ 2 + (y - c.y) ^ 2 >= reach * reach then ok = true break end
					k = f.recv[k]
				end
				if not ok and #pts > 0 then
					local x, y = pts[#pts][1], pts[#pts][2]
					ok = (x - c.x) ^ 2 + (y - c.y) ^ 2 >= (0.7 * reach) ^ 2 -- reached the sea or the edge near the foot
				end
				if not ok then -- keep the old half
					pts = {}
					for q = 1, n do
						if ((ax.x[q] - c.x) * dx + (ax.y[q] - c.y) * dy) * sg > 0 then pts[#pts + 1] = { ax.x[q], ax.y[q] } end
					end
					if sg < 0 then -- (ordered from the col outwards)
						local r = {}
						for q = #pts, 1, -1 do r[#r + 1] = pts[q] end
						pts = r
					end
				end
				halves[sIdx] = pts
			end
			local raw = {}
			for q = #halves[1], 1, -1 do raw[#raw + 1] = halves[1][q] end
			raw[#raw + 1] = { c.x, c.y }
			for q = 1, #halves[2] do raw[#raw + 1] = halves[2][q] end
			-- smoothed (moving average, ends kept)
			local x, y, R, m = {}, {}, M.TRACE_SMOOTH, #raw
			for q = 1, m do
				local r = min(R, q - 1, m - q)
				local sx, sy = 0, 0
				for t = q - r, q + r do sx, sy = sx + raw[t][1], sy + raw[t][2] end
				x[q], y[q] = sx / (2 * r + 1), sy / (2 * r + 1)
			end
			out[idx] = { x = x, y = y }
		end
	end
	return out
end

return M
