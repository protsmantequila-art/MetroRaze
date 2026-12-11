#!/bin/bash
# MetroRaze v3 Linux runtime test: compiles World/ + Sim/ + MathUtil (simd shimmed) and the pure
# AudioEngine helpers with Swift 5.10 on Linux and runs main.swift (T1..T8). Exit code = failures.
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
R="$(cd "$HERE/../.." && pwd)/App/Sources"
SW="${SWIFTC:-/workspace/metro-raze-ios-tools/swift-5.10.1-RELEASE-ubuntu22.04/usr/bin/swiftc}"
W="${WORK:-/tmp/mr-linux-runtime}"
rm -rf "$W/src" && mkdir -p "$W/src" "$W/mc"
for f in World/ArtCatalog.swift World/VoxelWorld.swift World/Structural.swift World/CityGenerator.swift Engine/MathUtil.swift Sim/*.swift; do
  for g in $(cd "$R" && ls $f); do
    sed -e 's/^import simd$//' -e 's/^import Metal$//' -e 's/^import MetalKit$//' "$R/$g" > "$W/src/$(basename $g)"
    grep -q "^import Foundation" "$W/src/$(basename $g)" || sed -i "1i import Foundation" "$W/src/$(basename $g)"
  done
done
python3 - "$R/Audio/AudioEngine.swift" "$W/src/audio_pure.swift" <<'PY'
import sys
src=open(sys.argv[1]).read()
def grab(start):
    i=src.index(start); depth=0; k=src.index('{',i)
    while True:
        c=src[k]
        if c=='{': depth+=1
        elif c=='}':
            depth-=1
            if depth==0: return src[i:k+1]
        k+=1
parts=[grab('    enum Layer: Int, CaseIterable')]+[grab(x) for x in ['    static func layer(for s: SFX)','    static func subWeight(_ s: SFX)','    static func spatialize(']]
open(sys.argv[2],'w').write("import Foundation\n/// verbatim copy of the pure AudioEngine helpers (AVFoundation-free)\nenum AudioEngine {\n"+"\n".join(parts)+"\n}\n")
PY
cd "$HERE"
"$SW" -O -module-cache-path "$W/mc" -import-objc-header bridge.h -Xcc -I"$HERE/inc" shim.swift "$W"/src/*.swift main.swift -use-ld=lld -o "$W/mr-runtime"
"$W/mr-runtime"
