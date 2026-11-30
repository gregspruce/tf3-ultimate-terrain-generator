# tools/ - offline runner for the UTG terrain core

`utg_run.py` runs the Lua core in `mod/content/scripts/ultimate_terrain_generator/core/` outside the game
(same code as the Studio window, Lua 5.2 via `lupa`). Not part of the mod; the game never loads this folder.

Setup (once):

    pip install lupa numpy pillow

Run:

    python tools/utg_run.py tools/cases/passes_ref.json
    python tools/utg_run.py tools/cases/passes_ref.json --size 8000 --name quick
    python tools/utg_run.py tools/cases/passes_ref.json --set tune.gullies=0 --name no_gullies

Close-ups at full 4 m resolution with `--crop X,Y,W,H` (metres): a W x H rectangle whose south-west corner is (X, Y),
measured from the map's south-west corner (X east, Y north, as in the game):

    python tools/utg_run.py tools/cases/passes_default.json --name before --crop 11250,7250,1500,1500
    python tools/utg_run.py tools/cases/passes_default.json --name after --set tune.gullies=0 --crop 11250,7250,1500,1500
    python tools/utg_run.py tools/cases/passes_default.json --name strip --crop 2000,11000,6000,1500
    python tools/compare.py tools/out/ab.png tools/out/before_crop.png:before tools/out/after_crop.png:"erosion 0"

Output in `tools/out/` (ignored by git):

- `<name>_shade.png` hillshade with height tint (water, lowland, upland, rock, snow above 330 m)
- `<name>_height.png` 16-bit heightmap, full 4 m resolution; metres = value / 16 - 1000
- `<name>_crop.png` (with `--crop`) the close-up; enlarged by a whole factor when under 1024 px
- `<name>_report.txt` the Report tab text, stage timings, height range
- `<name>.json` the settings used

Case files: `sizeX`, `sizeY` (metres) and `settings` as `pipeline.run` takes them
(see the header of `core/pipeline.lua`): mapType, relief 1-5, water 1-3, ships 0-2, side 0-5, seed, tune.
Slider values are multipliers: 100 % in the Studio = 1.0 here.

Timing (cloud VM, 1 core): 24 km map about 45 s, 6 km about 8 s.

## Geology prototype (branch geology-proto)

`tune.geology` sets the strength of the rock hardness (0 = map as before, 1 default, up to 2). Each run also writes
`<name>_K.npy` (hardness map). `geo_view.py` puts runs side by side, optionally with the hardness map:

    python tools/utg_run.py tools/cases/passes_default.json --name geo0  --set tune.geology=0
    python tools/utg_run.py tools/cases/passes_default.json --name geo15 --set tune.geology=1.5
    python tools/geo_view.py tools/out/geo_vergleich.png geo0 geo15 --k geo15
    python tools/geo_view.py tools/out/geo_mitte.png geo0 geo15 --region 9000,9000,8000,8000

## Speed

The runner uses LuaJIT when lupa has it (about 7 x faster; same heights and report as Lua 5.2 on the reference
maps). `--lua52` runs on Lua 5.2 as the game does: use it for a final check of anything that might depend on it.

## Fast iteration (utg_iter.py)

Runs the pipeline once, keeps it in memory and recomputes only the detail stage (and the scree) inside a window,
one panel per variant (about 1 s per variant):

    python tools/utg_iter.py tools/cases/passes_default.json --set tune.geology=1.5 \
        --window 14500,8500,2000,2000 --var "" --var "detail.WALL_H = 200" --stats --out tools/out/iter.png

`--var` is Lua run before the variant (globals `detail`, `gullies`, `settings`); `--reload` reloads detail.lua and
gullies.lua for every variant. Within ~200 m of the window's edge scree from walls outside the window is missing.
For a final check without images: `utg_run.py ... --report-only`.
