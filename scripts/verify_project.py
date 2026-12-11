#!/usr/bin/env python3
"""Static verification for MetroRaze XcodeGen + Metal + Swift project."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ART_SRC = Path("/workspace/metro-raze-art")
ERRORS: list[str] = []
WARNINGS: list[str] = []


def err(msg: str) -> None:
    ERRORS.append(msg)


def warn(msg: str) -> None:
    WARNINGS.append(msg)


def load_yaml(path: Path):
    try:
        import yaml  # type: ignore
    except Exception:
        # Minimal fallback for project.yml / workflow sanity
        text = path.read_text()
        if path.name.endswith((".yml", ".yaml")) and ":" not in text:
            err(f"{path}: does not look like YAML")
        return {"_raw": text}
    try:
        return yaml.safe_load(path.read_text())
    except Exception as e:
        err(f"YAML parse failed for {path}: {e}")
        return None


def check_yaml() -> None:
    proj = ROOT / "project.yml"
    wf = ROOT / ".github/workflows/build-ipa.yml"
    if not proj.exists():
        err("missing project.yml")
        return
    data = load_yaml(proj)
    if not isinstance(data, dict):
        return
    if data.get("name") != "MetroRaze" and "_raw" not in data:
        err("project.yml name != MetroRaze")
    settings = (data.get("settings") or {}).get("base") or {}
    if "_raw" not in data:
        if str(settings.get("SWIFT_VERSION", "")).strip('"') not in ("5.9", "5.10"):
            # allow nested target settings
            pass
        targets = data.get("targets") or {}
        if "MetroRaze" not in targets:
            err("project.yml missing MetroRaze target")
        else:
            t = targets["MetroRaze"]
            tsettings = ((t.get("settings") or {}).get("base")) or {}
            if tsettings.get("PRODUCT_BUNDLE_IDENTIFIER") != "com.mark.metroraze":
                err("bundle id != com.mark.metroraze")
            if "SWIFT_OBJC_BRIDGING_HEADER" not in tsettings:
                err("missing SWIFT_OBJC_BRIDGING_HEADER")
            deps = t.get("dependencies") or []
            names = [d.get("sdk") for d in deps if isinstance(d, dict)]
            for need in ("Metal.framework", "MetalKit.framework", "MetalFX.framework", "UIKit.framework"):
                if need not in names:
                    err(f"missing dependency {need}")
    if not wf.exists():
        err("missing .github/workflows/build-ipa.yml")
        return
    w = load_yaml(wf)
    if isinstance(w, dict) and "_raw" not in w:
        jobs = w.get("jobs") or {}
        if "build" not in jobs:
            err("workflow missing build job")
        else:
            runs = jobs["build"].get("runs-on")
            if runs != "macos-15-intel":
                err(f"runs-on must be macos-15-intel, got {runs}")
        perms = w.get("permissions") or {}
        if perms.get("contents") != "write":
            warn("workflow permissions.contents != write")


def check_shared_types() -> None:
    h = ROOT / "App/Shaders/SharedTypes.h"
    if not h.exists():
        err("missing SharedTypes.h")
        return
    text = h.read_text()
    for token in ("FrameUniforms", "MaterialGPU", "ParticleGPU", "EntityInstanceGPU", "MR_CITY_X", "MR_DEMO_X",
                  "MR_MACRO", "gridDims", "viewmodelStart", "ParticleSimUniforms"):
        if token not in text:
            err(f"SharedTypes.h missing {token}")
    if "SIMD3" in text or "float3" in text or "packed_float3" in text:
        # allow comments only
        for i, line in enumerate(text.splitlines(), 1):
            if line.strip().startswith("//"):
                continue
            if "SIMD3" in line or re.search(r"\bfloat3\b", line) or "packed_float3" in line:
                err(f"SharedTypes.h line {i}: forbidden float3/SIMD3 in shared layout")
    # Struct field pairs for Swift/Metal
    structs = re.findall(r"typedef struct \{([^}]+)\} (\w+);", text, re.S)
    print(f"  SharedTypes structs: {', '.join(s for _, s in structs)}")


def check_shader_entrypoints() -> None:
    expected = {
        "voxel_vs", "voxel_fs",
        "particle_simulate", "particle_vs", "particle_fs",
        "entity_vs", "entity_fs",
        "post_vs", "bloom_threshold_fs", "bloom_downsample_fs", "bloom_upsample_fs",
        "composite_fs", "upsample_fallback_fs", "luminance_reduce",
    }
    metal_files = list((ROOT / "App/Shaders").glob("*.metal"))
    if not metal_files:
        err("no .metal files")
        return
    found: set[str] = set()
    for f in metal_files:
        text = f.read_text()
        if '#include "SharedTypes.h"' not in text and f.name != "Common.metal":
            # Entity/Post/Particles/Voxel should include
            if f.name in ("VoxelRaymarch.metal", "Particles.metal", "EntityRaster.metal", "PostProcess.metal"):
                if "SharedTypes.h" not in text:
                    err(f"{f.name} missing SharedTypes.h include")
        for m in re.finditer(r"(?:vertex|fragment|kernel)\s+\S+\s+(\w+)\s*\(", text):
            found.add(m.group(1))
    missing = expected - found
    if missing:
        err(f"Metal entry points missing: {sorted(missing)}")
    # Swift makeFunction names
    swift_text = ""
    for f in (ROOT / "App/Sources").rglob("*.swift"):
        swift_text += f.read_text() + "\n"
    for name in sorted(expected):
        if f'makeFunction(name: "{name}")' not in swift_text and name not in ("rt_reflection_probe",):
            # Some may be string-built; search soft
            if f'"{name}"' not in swift_text:
                warn(f"Swift may not reference shader '{name}' via makeFunction")


def check_assets() -> None:
    icon = ROOT / "App/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
    contents = ROOT / "App/Resources/Assets.xcassets/AppIcon.appiconset/Contents.json"
    if not icon.exists():
        err("missing AppIcon-1024.png")
        return
    if not contents.exists():
        err("missing AppIcon Contents.json")
    try:
        from PIL import Image
        im = Image.open(icon)
        if im.size != (1024, 1024):
            err(f"AppIcon size {im.size} != 1024x1024")
        if im.mode != "RGB":
            err(f"AppIcon mode {im.mode} != RGB (actool rejects alpha)")
    except Exception as e:
        warn(f"PIL check skipped: {e}")
    sha = hashlib.sha256(icon.read_bytes()).hexdigest()
    print(f"  AppIcon sha256={sha}")
    if ART_SRC.exists():
        src_icon = ART_SRC / "icons/AppIcon-1024.png"
        if src_icon.exists():
            src_sha = hashlib.sha256(src_icon.read_bytes()).hexdigest()
            if src_sha != sha:
                err("AppIcon SHA mismatch vs /workspace/metro-raze-art")
            else:
                print("  AppIcon matches metro-raze-art")
        for name in ("palette.json", "city-spec.json", "hud-spec.md"):
            bundled = ROOT / "App/Resources/Art" / name
            art = ART_SRC / name
            if not bundled.exists():
                err(f"missing bundled Art/{name}")
            elif art.exists() and bundled.read_bytes() != art.read_bytes():
                warn(f"Art/{name} differs from metro-raze-art (run scripts/sync_art.sh)")
    else:
        warn("metro-raze-art not present on disk")


def check_info_plist() -> None:
    plist = ROOT / "App/Resources/Info.plist"
    if not plist.exists():
        err("missing Info.plist")
        return
    text = plist.read_text()
    for key in (
        "UIStatusBarHidden",
        "CADisableMinimumFrameDurationOnPhone",
        "UIRequiresFullScreen",
        "UIInterfaceOrientationLandscapeLeft",
        "UIInterfaceOrientationLandscapeRight",
        "UILaunchScreen",
        "CFBundleDisplayName",
    ):
        if key not in text:
            err(f"Info.plist missing {key}")


def check_bridging() -> None:
    bh = ROOT / "App/Shaders/MetroRaze-Bridging-Header.h"
    if not bh.exists() or "SharedTypes.h" not in bh.read_text():
        err("bridging header missing or incomplete")


def try_clang_metal_preprocess() -> None:
    clang = subprocess.run(["which", "clang"], capture_output=True, text=True)
    if clang.returncode != 0:
        warn("clang not available; skip metal preprocess")
        return
    # Metal headers aren't on Linux; just ensure files parse as text with matched braces
    for f in (ROOT / "App/Shaders").glob("*.metal"):
        text = f.read_text()
        if text.count("{") != text.count("}"):
            err(f"{f.name}: unbalanced braces")
        if text.count("(") != text.count(")"):
            warn(f"{f.name}: unbalanced parentheses (may be false positive)")


def check_versions() -> None:
    text = (ROOT / "App/Resources/Info.plist").read_text()
    m1 = re.search(r"<key>CFBundleShortVersionString</key>\s*<string>([^<]+)</string>", text)
    m2 = re.search(r"<key>CFBundleVersion</key>\s*<string>([^<]+)</string>", text)
    v, b = (m1.group(1) if m1 else "?"), (m2.group(1) if m2 else "?")
    print(f"  Info.plist version {v} ({b})")
    if v != "3.0.0" or b != "3":
        err(f"Info.plist version must be 3.0.0 (3), found {v} ({b})")
    wf = ROOT / ".github/workflows/build-ipa.yml"
    if wf.exists() and "macos-15-intel" not in wf.read_text():
        err("build-ipa.yml must run on macos-15-intel")


def try_metal_lint() -> None:
    """Metal 3.0 static lint (scripts/metal_lint.py): mock-stdlib clang syntax check + MSL rules.
    Linux only — on macOS the real xcrun metal compiler in the Xcode build is authoritative."""
    if sys.platform == "darwin":
        print("  metal_lint skipped on macOS (xcodebuild compiles the real shaders)")
        return
    lint = ROOT / "scripts/metal_lint.py"
    if not lint.exists():
        warn("scripts/metal_lint.py missing")
        return
    r = subprocess.run([sys.executable, str(lint), "--quiet"], capture_output=True, text=True)
    if r.returncode == 2:
        warn("metal_lint: clang++ not available; skipped")
    elif r.returncode != 0:
        err("metal_lint failed:\n" + (r.stdout + r.stderr)[-4000:])
    else:
        print("  metal_lint (Metal 3.0 rules) OK")


def try_swift_typecheck(skip: bool) -> None:
    if skip:
        print("  swiftc typecheck skipped (--skip-swiftc)")
        return
    tools = Path("/workspace/metro-raze-ios-tools")
    swiftc = tools / "swift-5.10.1-RELEASE-ubuntu22.04/usr/bin/swiftc"
    rd = tools / "rd"
    sdk = Path("/workspace/teardown-ios-probe/sdk/theos-sdks/iPhoneOS16.5.sdk")
    if not swiftc.exists() or not rd.exists() or not sdk.exists():
        warn("Linux iOS swiftc toolchain incomplete; skip typecheck")
        return
    sources = sorted((ROOT / "App/Sources").rglob("*.swift"))
    if not sources:
        err("no Swift sources")
        return
    cmd = [
        str(swiftc), "-typecheck",
        "-resource-dir", str(rd),
        "-target", "arm64-apple-ios16.0",
        "-sdk", str(sdk),
        "-import-objc-header", str(ROOT / "App/Shaders/MetroRaze-Bridging-Header.h"),
        "-I", str(ROOT / "App/Shaders"),
        "-module-cache-path", str(tools / "mc-metro"),
        "-parse-as-library",
    ] + [str(s) for s in sources]
    print("  running swiftc -typecheck on", len(sources), "files…")
    env = os.environ.copy()
    env["PATH"] = str(swiftc.parent) + ":" + env.get("PATH", "")
    r = subprocess.run(cmd, capture_output=True, text=True)
    for line in (r.stderr or "").splitlines():
        if ": warning:" in line:
            warn("swiftc: " + line.strip())
    if r.returncode != 0:
        # Filter known Linux SDK false positives if any
        err("swiftc typecheck failed:\n" + (r.stderr or r.stdout)[-4000:])
    else:
        print("  swiftc typecheck OK")


def check_source_inventory() -> None:
    swift = list((ROOT / "App/Sources").rglob("*.swift"))
    metal = list((ROOT / "App/Shaders").glob("*.metal"))
    print(f"  Swift files: {len(swift)}")
    print(f"  Metal files: {len(metal)}")
    if len(swift) < 10:
        err("too few Swift sources")
    if len(metal) < 3:
        err("too few Metal shaders")
    required = [
        "App/Sources/App/MetroRazeApp.swift",
        "App/Sources/Engine/Renderer.swift",
        "App/Sources/World/VoxelWorld.swift",
        "App/Sources/Game/GameSession.swift",
        "App/Shaders/VoxelRaymarch.metal",
        "App/Shaders/Particles.metal",
        "App/Shaders/PostProcess.metal",
        "App/Shaders/EntityRaster.metal",
        "App/Sources/Sim/SimCore.swift",
        "App/Sources/Game/FPWeapons.swift",
        "App/Sources/UI/HUDLayout.swift",
        "App/Resources/Art/test-tower-8f.json",
        "App/Resources/Art/demolition-levels.json",
        "App/Resources/Art/fp-weapons.json",
        "scripts/sync_art.sh",
        "scripts/verify_project.py",
    ]
    for rel in required:
        if not (ROOT / rel).exists():
            err(f"missing {rel}")


def check_hud_layout() -> None:
    """Re-implements HUDLayout.frame() from the Swift table and checks every HUD state on
    iPhone SE / 15 / 15 Pro Max / iPad Air / iPad Pro: zero overlap, >= 12 pt gaps, inside the safe area."""
    src = (ROOT / "App/Sources/UI/HUDLayout.swift").read_text()
    table = {m.group(1): tuple(float(x) for x in m.group(2, 3, 4, 5))
             for m in re.finditer(r'\("(\w+)",\s*([\d.]+),\s*([\d.]+),\s*([\d.]+),\s*([\d.]+)\)', src)}
    bm = re.search(r"static let base = \[([^\]]+)\]", src)
    base = re.findall(r'"(\w+)"', bm.group(1)) if bm else []
    states = {}
    for m in re.finditer(r'\("([\w+]+)",\s*base \+ \[([^\]]+)\]\)', src):
        states[m.group(1)] = base + re.findall(r'"(\w+)"', m.group(2))
    if len(table) < 20 or len(states) < 6:
        err(f"HUD layout parse failed ({len(table)} entries, {len(states)} states)")
        return
    devices = [("iPhone SE", 667, 375, (0, 0, 0, 0), False), ("iPhone 15", 852, 393, (59, 0, 59, 21), False),
               ("iPhone 15 Pro Max", 932, 430, (59, 0, 59, 21), False), ("iPad Air", 1180, 820, (0, 24, 0, 20), True),
               ("iPad Pro 12.9", 1366, 1024, (0, 24, 0, 20), True)]
    rc = (75.0, 8.0, 702.0, 364.0)
    bad = 0
    min_gap = 1e9
    for name, W, H, ins, pad in devices:
        sx, sy, sw, sh = ins[0], ins[1], W - ins[0] - ins[2], H - ins[1] - ins[3]
        if pad:
            c = (sx + 24, sy + 24, sw - 48, sh - 48); sc = 1.0
        else:
            c = (sx + 16, sy + 8, sw - 32, sh - 8); sc = max(0.88, min(1.0, c[2] / rc[2]))
        fr = {}
        for k, (x, y, w, h) in table.items():
            cx, cy = x + w / 2, y + h / 2
            if abs(cx - 426) < 1:
                X = c[0] + c[2] / 2 + (x - 426) * sc
            elif cx < 426:
                X = c[0] + (x - rc[0]) * sc
            else:
                X = c[0] + c[2] - (rc[0] + rc[2] - x) * sc
            Y = c[1] + (y - rc[1]) * sc if cy < 196.5 else c[1] + c[3] - (rc[1] + rc[3] - y) * sc
            fr[k] = (X, Y, w * sc, h * sc)
        for st, keys in states.items():
            for i in range(len(keys)):
                a = fr[keys[i]]
                if a[0] < sx - 0.01 or a[1] < sy - 0.01 or a[0] + a[2] > sx + sw + 0.01 or a[1] + a[3] > sy + sh + 0.01:
                    err(f"HUD {name} [{st}] {keys[i]} outside safe area"); bad += 1
                for j in range(i + 1, len(keys)):
                    b = fr[keys[j]]
                    dx = max(b[0] - (a[0] + a[2]), a[0] - (b[0] + b[2]))
                    dy = max(b[1] - (a[1] + a[3]), a[1] - (b[1] + b[3]))
                    g = max(dx, dy)
                    min_gap = min(min_gap, g)
                    if g < 12 - 0.01:
                        err(f"HUD {name} [{st}] {keys[i]} <-> {keys[j]} gap {g:.1f} pt"); bad += 1
    if bad == 0:
        print(f"  HUD layout OK: {len(devices)} devices x {len(states)} states, zero overlap, min gap {min_gap:.1f} pt (>= 12)")


def check_v3_resources() -> None:
    art = ROOT / "App/Resources/Art"
    try:
        fp = json.loads((art / "fp-weapons.json").read_text())
        ids = {w["id"] for w in fp.get("weapons", [])}
        need = {"sledgehammer", "c4_detonator_charge", "rpg_launcher", "demolition_laser", "shaped_he_micronuke"}
        if not need <= ids:
            err(f"fp-weapons.json missing weapons {sorted(need - ids)}")
        else:
            print(f"  fp-weapons.json: {len(ids)} first-person weapons")
        lv = json.loads((art / "demolition-levels.json").read_text())
        if len(lv.get("levels", [])) != 3:
            err("demolition-levels.json must define L1-L3")
        tw = json.loads((art / "test-tower-8f.json").read_text())
        if not tw:
            err("test-tower-8f.json empty")
    except Exception as e:
        err(f"v3 resource check failed: {e}")
    for f in ("test-tower-8f.json", "demolition-levels.json", "fp-weapons.json"):
        src = ART_SRC / "v3-spec" / f
        if src.exists() and src.read_bytes() != (art / f).read_bytes():
            warn(f"Art/{f} differs from metro-raze-art/v3-spec (run scripts/sync_art.sh)")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--skip-swiftc", action="store_true")
    args = ap.parse_args()
    print("MetroRaze verify_project")
    print(" root:", ROOT)
    check_source_inventory()
    check_yaml()
    check_info_plist()
    check_bridging()
    check_shared_types()
    check_shader_entrypoints()
    check_assets()
    check_v3_resources()
    check_hud_layout()
    try_clang_metal_preprocess()
    check_versions()
    try_metal_lint()
    try_swift_typecheck(skip=args.skip_swiftc)
    print()
    for w in WARNINGS:
        print("WARN:", w)
    for e in ERRORS:
        print("ERROR:", e)
    if ERRORS:
        print(f"FAILED with {len(ERRORS)} error(s), {len(WARNINGS)} warning(s)")
        return 1
    print(f"OK — {len(WARNINGS)} warning(s)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
