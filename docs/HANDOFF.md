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
