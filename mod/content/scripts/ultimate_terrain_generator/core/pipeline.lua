--[[
pipeline.lua - runs the whole terrain generation: settings in, full-resolution heightmap and report out
(pure Lua 5.2; the same code runs in the game and in a standalone Lua 5.2 for testing).

USE
  local pipeline = require "ultimate_terrain_generator::/scripts/ultimate_terrain_generator/core/pipeline.lua"
  local result = pipeline.run(settings, map [, hooks])
    settings = { mapType = "great_river_valley" | "delta_lowlands" | "mountain_passes",
                 relief = 1..5 (M.RELIEF: Gentle, Moderate, Hilly, Rugged, Mountainous; nil = M.DEFAULT_RELIEF,
                          3, Hilly), water = 1..3 (Dry, Normal, Wet),
                 ships = nil (map type default) | 0 (None) | 1 (One) | 2 (Several), seed = number or string,
                 side = 0 (from the seed) | 1..4 (feature side north, east, south, west; shapes.TYPES[id].side;
                          on Sea Strait the direction East-West, North-South, Diagonal SW-NE, NW-SE: side.choices)
                        | 5 (Sea side None: no sea; only where shapes.TYPES[id].side.none),
                 sea = nil (the sea, as designed) | false (Sea None: no sea; only where
                       shapes.TYPES[id].side.seaChoice, Great River Valley; ignored elsewhere),
                 tune = { key = multiplier } (optional; Advanced settings, 1 = as designed; M.TUNE lists them) }
    map      = { sizeX, sizeY }  map size in metres (the heightmap has sizeX / 4 + 1 nodes per row)
    hooks    = { tick = function() end (called often; may yield), stage = function(name) end,
                 note = function(text) end (what runs now, for the player), progress = function(share) end }
  result = { heights (flat array, index j * w + i + 1, metres, as GameMap.heightmap), w, h,
             report (report.lua), paths (river courses), lakes, corridors (pass routes, passes.lua),
             strait, lanes (Sea Strait: its axis every 25 m with half-width and narrows indices; the carved lane),
             coarse = { g, h, kind, A, B, U },
             timings = { {stage, seconds}... }, settings (normalised) }

  For the editor window (M2) the work must not freeze the game: pipeline.job(settings, map) returns a job;
  call job:step(seconds) once per frame until it returns true, then read job.result (or job.error).

STAGES
  shape (shapes.lua) -> drainage (hydrology.lua) -> rivers (rivers.lua) -> landform (landform.lua, passes.lua)
  -> detail + carve (detail.lua) -> report (report.lua)
]]

local P = "ultimate_terrain_generator::/scripts/ultimate_terrain_generator/core/"
local shapes = require(P .. "shapes.lua")
local hydrology = require(P .. "hydrology.lua")
local rivers = require(P .. "rivers.lua")
local landform = require(P .. "landform.lua")
local detail = require(P .. "detail.lua")
local geology = require(P .. "geology.lua")
local rockerosion = require(P .. "rockerosion.lua")
local report = require(P .. "report.lua")

local M = {}

local clock = (os ~= nil and os.clock) or function() return 0 end
local floor, ceil, max, min = math.floor, math.ceil, math.max, math.min

M.MAP_TYPES = shapes.ORDER
-- Relief levels as data (index = settings.relief), so a host window can list them. Run 6: Flat dropped (the owner:
-- too uninteresting; Gentle is easy enough), Moderate and Rugged added between Gentle, Hilly and Mountainous.
M.RELIEF = {
	{ key = "gentle", label = "Gentle" },
	{ key = "moderate", label = "Moderate" },
	{ key = "hilly", label = "Hilly" },
	{ key = "rugged", label = "Rugged" },
	{ key = "mountainous", label = "Mountainous" },
}
-- the Relief a new Studio session starts with and normalise uses when settings.relief is nil: Hilly, the middle step
-- (owner 2026-10-12, REVIEW B1)
M.DEFAULT_RELIEF = 3
M.A_WATER = { 30e6, 12e6, 5e6 } -- m^2 drained before a channel holds water: Dry, Normal, Wet (11 km map)
M.MIN_RIVER = 1500              -- m: shorter leaf rivers are dropped (a map type may set preset.minRiver, e.g. islands)
M.MAX_COARSE = 300000           -- coarse nodes: the cell is the smallest of 16, 32, 64 m within this
M.PIT_DEPTH = 0.5               -- organisation-field units: shallower pits are not lake sites
-- Advanced settings (run 5: the owner asked for more control than presets): multipliers on the designed values,
-- 1 = as designed, clamped to 0 .. max. Order = Studio order; group = the Studio's heading above the slider; needs = the
-- preset key the slider's effect needs (shapes TYPES[].preset): the Studio hides it on map types without that key.
M.TUNE = {
	{ key = "height", max = 2, group = "Landscape" },     -- overall height: the Relief target (landform.RELIEF_P99), hills included
	{ key = "hills", max = 2, group = "Landscape" },      -- share of the land that is hill country (landform.HILL_COVER)
	{ key = "hillHeight", max = 2, group = "Landscape" }, -- height of the hills (landform.HILL_AMP)
	{ key = "detail", max = 2, group = "Landscape" },     -- surface detail on hills and slopes (detail.DETAIL_AMP)
	{ key = "gullies", max = 2, group = "Rock and erosion" },    -- erosion: spurs and gullies down the slopes (gullies.K1, K2)
	{ key = "rockErosion", max = 2, group = "Rock and erosion", needs = "geology" }, -- water and rockfall on steep rock (rockerosion.lua)
	{ key = "geology", max = 2, group = "Rock and erosion", needs = "geology" }, -- rock hardness: bands along the range, inclusions (geology.lua)
	{ key = "rockSteps", max = 2, group = "Rock and erosion", needs = "geology" }, -- rock walls where hard rock lies above softer rock (detail.lua)
	{ key = "strata", max = 2, group = "Rock and erosion", needs = "geology" }, -- rock beds: hard beds stand as walls, soft beds weather back (detail.lua)
	{ key = "talus", max = 2, group = "Rock and erosion", needs = "geology" }, -- scree cones below the rock walls (detail.talus)
	{ key = "coast", max = 2, group = "Water and coast" },      -- coast roughness (shapes.COAST_RAG)
	{ key = "rivers", max = 2, group = "Water and coast" },     -- number of rivers (divides the drained area a river needs)
	{ key = "lakes", max = 3, group = "Water and coast" },      -- number of lakes (landform.LAKES_PER_WATER)
	{ key = "meander", max = 2, group = "Water and coast" },    -- how strongly rivers wind
	{ key = "valley", max = 2, group = "Water and coast" },     -- width of river valleys and floodplains
}

function M.normalise(settings)
	local s = {}
	for k, v in pairs(settings or {}) do s[k] = v end
	s.mapType = shapes.TYPES[s.mapType or ""] and s.mapType or "great_river_valley"
	s.relief = min(#M.RELIEF, max(1, floor(s.relief or M.DEFAULT_RELIEF)))
	s.water = min(3, max(1, floor(s.water or 2)))
	-- feature side (0 = from the seed; 1..4 = shapes.SIDES north, east, south, west; 5 = shapes.SIDE_NONE, no sea, only
	-- on types that offer it, else from the seed); types without a side ignore it
	local side, T = floor(tonumber(s.side) or 0), shapes.TYPES[s.mapType]
	local maxSide = (T.side and T.side.none) and shapes.SIDE_NONE or 4
	if side == shapes.SIDE_NONE and maxSide < shapes.SIDE_NONE then side = 0 end
	s.side = T.side and min(maxSide, max(0, side)) or 0
	-- Sea None on a type whose sea is a setting of its own (shapes side.seaChoice: Great River Valley; owner 2026-10-12,
	-- REVIEW B8): false = no sea; nil (the sea) everywhere else, so every request that does not use it is unchanged.
	-- An explicit if: the idiom "cond and false or nil" can never give false.
	s.sea = nil
	if T.side and T.side.seaChoice and settings and settings.sea == false then s.sea = false end
	if s.ships == nil then s.ships = shapes.TYPES[s.mapType].preset.ships end
	s.ships = min(2, max(0, floor(s.ships)))
	if s.seed == nil then s.seed = 1 end
	local tune = {}
	for _, t in ipairs(M.TUNE) do
		local v = tonumber(settings and settings.tune and settings.tune[t.key]) or 1
		tune[t.key] = min(t.max, max(0, v))
	end
	s.tune = tune
	return s
end

function M.coarseGrid(sizeX, sizeY)
	local Wf, Hf = floor(sizeX / 4 + 0.5) + 1, floor(sizeY / 4 + 0.5) + 1
	local cell = 64
	for _, c in ipairs({ 16, 32, 64 }) do
		if (sizeX / c + 1) * (sizeY / c + 1) <= M.MAX_COARSE then cell = c break end
	end
	local R = cell / 4
	return { w = ceil((Wf - 1) / R) + 1, h = ceil((Hf - 1) / R) + 1, cell = cell }, Wf, Hf
end

function M.run(settings, map, hooks)
	hooks = hooks or {}
	-- ctx.note: what runs now, in words for the player (the Studio's status line); ctx.progress: share done of a long step
	local ctx = { tick = hooks.tick or function() end, note = hooks.note or function() end,
		progress = hooks.progress or function() end }
	local s = M.normalise(settings)
	local g, Wf, Hf = M.coarseGrid(map.sizeX, map.sizeY)
	local timings = {}
	local t0 = clock()
	local function stage(name)
		local t = clock()
		timings[#timings + 1] = { name, t - t0 }
		t0 = t
		if hooks.stage then hooks.stage(name) end
	end

	ctx.note("Raising the mountains")
	local shape = shapes.build(s.mapType, g, s.seed, ctx, s.tune, s.side, s.sea)
	-- rock hardness (geology.lua) only on map types that opt in (preset.geology: Mountain Range with Passes, the type
	-- it was tuned on; other types got puddles from the steeper hard rock)
	if s.tune.geology > 0 and shape.preset.geology then
		ctx.note("Folding the rock layers")
		shape.K, shape.phi = geology.build(shape, g, s.seed, ctx)
		shape.geo = s.tune.geology
	end
	stage("shape")

	ctx.note("Finding where the water flows")
	local f = hydrology.flood(shape.B, g, shape.sea, shape.outlets, ctx)
	local A = hydrology.accumulate(f, g, shape.inflows)
	local deps = hydrology.depressions(f, shape.B, g, M.PIT_DEPTH)
	-- the water threshold follows the map area (11 km map = 1), so small maps still get a river network
	local areaScale = min(1.5, max(0.35, map.sizeX * map.sizeY / (11264 * 11264)))
	local aWater = M.A_WATER[s.water] * shape.preset.rivers * areaScale / max(0.1, s.tune.rivers)
	local rv, water = hydrology.rivers(f, A, g, aWater, shape.preset.minRiver or M.MIN_RIVER)
	stage("drainage")

	ctx.note("Laying out the rivers")
	local paths, shipTo, fpNode = rivers.build({ f = f, A = A, rivers = rv, aWater = aWater }, g, shape,
		{ ships = s.ships, meander = shape.preset.meander * s.tune.meander, seed = s.seed }, ctx)
	stage("rivers")

	ctx.note("Shaping hills and valleys")
	local lf = landform.build(shape, { f = f, A = A, water = water, depressions = deps }, paths, fpNode, g, s, ctx)
	-- ship channels run on to water as deep as themselves; oxbow lakes need the final floodplains (both carved later)
	rivers.extendMouths(paths, lf.h, lf.kind, g, detail.SHIP_BED)
	for _, p in ipairs(rivers.oxbows(paths, lf.h, lf.kind, g, s)) do paths[#paths + 1] = p end
	stage("landform")

	ctx.note("Adding surface detail and gullies")
	local H, walls = detail.upsample(lf.h, g, Wf, Hf, lf.kind, s, shape.preset, s.seed, ctx, lf.rough, lf.steps, lf.K, nil, lf.strata, lf.strataSl, shape.phi)
	if lf.strata then
		ctx.note("Weathering the rock")
		rockerosion.run(H, Wf, Hf, lf.strata, shape.K, g, s, s.seed, ctx)
	end
	ctx.note("Piling up the scree")
	detail.talus(H, Wf, Hf, walls, s.tune.talus, ctx)
	stage("detail")
	ctx.note("Cutting the river beds")
	detail.carve(H, Wf, Hf, paths, ctx)
	-- Sea Strait: the shipping lane where the strait is narrow (shapes.lua out.lanes; not a river, so not in paths): ships
	-- always pass end to end, whatever the coarse cell does to a throat
	if shape.lanes then detail.carve(H, Wf, Hf, shape.lanes, ctx) end
	stage("carve")

	-- (shape.strait: the strait's axis, Sea Strait only; the report measures its crossings along it)
	ctx.note("Measuring the map")
	local rep = report.build(H, Wf, Hf, paths, lf.lakes, ctx, lf.corridors,
		{ g = g, kind = lf.kind, strait = shape.strait })
	-- what the settings asked for, so the report can say when the map could not give it (offline settings test 2026-10-08:
	-- Ship rivers One/Several on maps with no large river, Lakes above 100 % with no more lake sites)
	rep.shipsAsked, rep.lakesWanted = s.ships, lf.lakesWanted
	stage("report")

	return {
		heights = H, w = Wf, h = Hf, report = rep, paths = paths, lakes = lf.lakes, corridors = lf.corridors,
		strait = shape.strait, lanes = shape.lanes, -- (Sea Strait only: its axis and the carved lane; tools measure them)
		timings = timings, settings = s,
		coarse = { g = g, h = lf.h, kind = lf.kind, A = A, B = shape.B, U = shape.U, K = shape.K, water = water,
			orientation = shape.orientation },
	}
end

-- Frame-budget runner: the pipeline runs in a coroutine that yields whenever its time slice is used up.
function M.job(settings, map, hooks)
	hooks = hooks or {}
	local deadline = 0
	local job = { done = false }
	local co = coroutine.create(function()
		return M.run(settings, map, {
			stage = function(name)
				job.stage = name
				if hooks.stage then hooks.stage(name) end
			end,
			note = function(text) job.note, job.progress = text, nil end,
			progress = function(share) job.progress = share end,
			tick = function()
				if clock() > deadline then coroutine.yield() end
			end,
		})
	end)
	function job.step(self, seconds)
		if self.done then return true end
		deadline = clock() + (seconds or 0.02)
		local ok, res = coroutine.resume(co)
		if not ok then
			self.done, self.error = true, tostring(res)
		elseif coroutine.status(co) == "dead" then
			self.done, self.result = true, res
		end
		return self.done
	end
	return job
end

return M
