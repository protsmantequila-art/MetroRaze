# MetroRaze HANDOFF

## Paths
- Project: `/workspace/metro-raze-ios/`
- Art (read-only source): `/workspace/metro-raze-art/` (synced into `App/Resources/Art` + AppIcon)

## What was built
Native Swift 5.9 + Metal 3.0 voxel ray-marcher megacity game with XcodeGen + GitHub Actions unsigned IPA pipeline.

### Engine
- Shared CPU/GPU layout in `App/Shaders/SharedTypes.h` (16-byte aligned, no float3)
- 512×128×512 `r8Uint` voxels + 64×16×64 coarse occupancy, incremental dirty brick upload
- 2-level DDA in `Common.metal.h` / `VoxelRaymarch.metal`
- Soft shadows, voxel AO, Fresnel reflections, analytic bay water
- Hardware RT adapter (`HardwareRT.swift` + optional `rt_reflection_probe` kernel) gated on `supportsRaytracing`
- MetalFX spatial scaler (HDR) with bilinear fallback
- GPU particles (32 768) + Bloom + ACES composite
- High/Med quality scales 0.75 / 0.55

### Gameplay
- City zones from `city-spec.json` (CBD 13 towers, bridge, commercial, 10 fuel tanks, airport 234 m runway, boulevard, park, docks, river)
- Air wall ±650 m (hard clamp from art)
- Foot: hammer / C4 / RPG / laser / airstrike
- Tank: 120 mm + coax MG; Fighter: gun / AGM / bombs
- HUD per `hud-spec.md` (safe-area, radar, sticks, quality/FPS/RT/FX chips)

### CI
`.github/workflows/build-ipa.yml` on `macos-15-intel`: xcodegen → xcodebuild unsigned → IPA → artifact → GH Release

## Verification on this Linux box
```
python3 scripts/verify_project.py
```
Result: OK (swiftc -typecheck against iPhoneOS16.5.sdk + Swift 5.10.1 linux toolchain).

## Not verified here
- Real Xcode / Metal.metallib compile on macOS
- Device / Simulator runtime, 120 Hz, haptics, true MetalFX/RT hardware paths

## Sync art
```
bash scripts/sync_art.sh
```
AppIcon SHA256: `00896a08a80fd481cbb2d0cfadb7e761f4ae7f163315ab9f5fd2bcf5ef7ddee4`

## v2.0.0 (build 2) overhaul
- Controls: sign-fixed look/steer for foot/tank/turret/jet (yaw += turns LEFT; drag right -> yaw -=), jet bank/pitch model fixed.
- Rendering: Metal [0,1] projection, voxel pass writes `[[depth(any)]]` + linear depth, entities depth-tested (lessEqual, CCW front, back cull),
  particles test scene depth (`.sample(s, uv).r` vs view depth), ping-pong bloom downsample + additive upsample, GPU luminance auto-exposure,
  triple buffering (semaphore 3, per-slot staging rings, private textures), entity cap MR_MAX_ENTITIES, honest reflection label (DDA REFL / REFL OFF; no RT kernel).
- World: `CityGenerator.swift` (12 archetypes from architecture-upgrade.json), water mask texture, 4^3 bricks, protected bedrock.
- Destruction: `Structural.swift` flood-fill collapse -> debris chunks -> rubble; chain explosions for oil drums / gas tanks.
- Gameplay: `GameSession.swift` rewritten (AABB foot physics + swimming, tank ground-follow + soft crush, jet takeoff/landing/stall/air wall,
  contextual ENTER/EXIT, cooldown-enforced weapons, pause never blocks the frame loop).
- Audio: 10-node player pool with per-effect rate limits.
- HUD: new touch layout (no overlaps, >= 12 pt gaps), FIRE drag aims, SPRINT/BOOST hold, ALT/BOMB/DETONATE, radar with building footprints + vehicles.
- Tooling: `scripts/metal_lint.py` (mock-stdlib clang syntax pass + Metal 3.0 rules), wired into `verify_project.py` on Linux.

## v3.0.0 (build 3) upgrade
Scenes: default **10 cm demolition field** (8F test tower from `test-tower-8f.json`, 256×320×256, 384×320×384 on
high-tier devices: ≥ 6 GB RAM or Apple M) plus the **1 m city** sandbox (512×128×512). The renderer reallocates the voxel /
coarse / macro / water textures on scene switch (`Renderer.setWorld`), FIFO dirty-brick uploads ≤ 4096 bricks per frame,
coarse/macro cells uploaded only for the bricks actually sent (GL-5).

### Sim (`App/Sources/Sim/`, platform-free, authoritative)
- `SimCore`: scene load / instant reset (snapshot restore), explosions, hammer / laser digs, disasters, replay recorder,
  rotation-only trauma shake, entity list for the renderer.
- `MemberGraph`: ~400-node structural solver (columns / beams / core / slab panels, Vierendeel bridging).
  Demand/capacity ≥ 0.85 starts the 1–3 s telegraph (micro-tilt 0.5°→3.5°, cracks, seam dust, groans);
  **overload creep** (new in this pass): a member held at 0.85–1.0 loses up to 18 % capacity during its telegraph, so
  clear overloads end in failure and marginal ones hold with cracks only. Debug "collapse delay" slider adds 0–3 s.
- `RigidBodies`: debris bodies, splits on impact, bake back as rubble (glass → shards, never pane glass, GL-7).
- `ChainReactions`: drums cook off, pipes burst (jets), e-boxes spark and can ignite drums.
- `Disasters`: quake M4.0–9.5 (PGA table, lateral load into the member graph, glass shake-out), tornado
  (Rankine vortex, strip + lift ≤ 60 chunks; lifted debris now ejected near the funnel top, 0.8 × height, instead
  of instantly when stripped off a 30 m roof), meteor shower (2 s ring warning, 8 impacts in the demo field).
- `Levels`: L1–L3 from `demolition-levels.json` (loadout / explosive budget, protected buildings + collateral %,
  safe collapse sector, 1–3 stars, `LevelProgress` in UserDefaults, rewards unlock vehicles / disasters).

### Game / UI
- `FPWeapons.swift`: 5 micro-voxel first-person weapons from `fp-weapons.json` (hammer, C4 + detonator, RPG, laser,
  shaped HE / micro-nuke) with idle breath / sway, walk bob, swing keyframes, recoil, laser jitter, RPG reload,
  emissive parts; drawn in camera space after the world with a 0–0.02 depth range (`viewmodelStart`).
- `Weapons.swift`: demolition vs city tuning, muzzle-obstruction + converging launch direction (GL-3), weapon rays use
  the same shaken camera basis as the picture (GL-4), laser charge / overheat, C4 placement + detonate.
- `GameSession.swift`: 8F tower by default, vehicle summon (tank / fighter, 3 s cooldown in sandbox, 45/90 s in levels,
  locked until earned in levels), disasters placement (tornado / meteors ring), slow-mo 1 → 0.5 → 0.25 (world only),
  free cam, replay (orbit / top / player cams), instant reset, debug params (shake, dust, collapse delay, debris cap
  200–3000, quake magnitude 4.0–9.5), third-person camera clip with 5-ray probe (GL-6).
- `AudioEngine.swift`: 8 mix layers (sub / crack / steel / glass / blast / water / electric / ui), positional delay
  d / 340 m/s, inverse-distance gain, stereo pan, time-scaled with slow-mo, sub-bass thump for heavy events.
- HUD: `HUDLayout.swift` (reference rects from `v3-vfx-hud.md`, states foot / foot+drawer / tank / tank+drawer /
  fighter / placement / replay / freecam, safe-area + phone scale), `HUDPanels.swift` (exclusive drawers Vehicles /
  Disasters / Scenes & Levels / Debug, hull indicator, replay scrubber, level result card), `HUDRootView.swift`.
  JUMP / FIRE overlap fixed; verify_project.py recomputes every rect for iPhone SE / 15 / 15 Pro Max / iPad Air /
  iPad Pro and fails on any overlap or gap < 12 pt.

### Verification
```
python3 scripts/verify_project.py          # 0 errors, 0 warnings
tests/linux-runtime/run.sh                 # Swift 5.10 Linux runtime test, exit code = number of failures
```
Known limits: real Xcode/metallib build and device play-testing not done on this box; member-graph solve peaks at
~1.9 ms on the frame a multi-member telegraph starts (predictCascade), otherwise ≤ 0.3 ms; runtime-test statistics
(body counts, star results) vary slightly run to run because rigid-body budgets are time-sliced.
