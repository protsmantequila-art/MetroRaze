# MetroRaze

Native **Swift + Metal** voxel ray-marched megacity destruction game for iPhone / iPad (landscape).

## Features

- 512×128×512 destructible city with 2-level DDA (8³ coarse grid + fine voxels)
- Golden-hour lighting, voxel soft shadows, AO, reflections
- Hardware ray tracing adapter (`device.supportsRaytracing`) for dynamic entities on M5/A17+
- MetalFX spatial upscaling with bilinear fallback
- GPU particle compute (32k), Bloom + ACES Filmic
- On-foot (5 weapons), tank, fighter — industrial HUD per `hud-spec.md`
- Art-driven `palette.json` / `city-spec.json` from `/workspace/metro-raze-art`

## Build (macOS / GitHub Actions)

```bash
brew install xcodegen
bash scripts/sync_art.sh   # optional if art tree present
xcodegen generate
xcodebuild -project MetroRaze.xcodeproj -scheme MetroRaze -configuration Release \
  -sdk iphoneos -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
```

CI workflow: `.github/workflows/build-ipa.yml` (macos-15) publishes `MetroRaze-unsigned.ipa`.

## Verify (Linux / CI)

```bash
python3 scripts/verify_project.py
```

## Layout

```
App/Sources/{App,Engine,Game,World,UI,Audio}
App/Shaders/{SharedTypes.h,*.metal}
App/Resources/{Art,Assets.xcassets,Info.plist}
project.yml
.github/workflows/build-ipa.yml
```
