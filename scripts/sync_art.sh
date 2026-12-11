#!/usr/bin/env bash
# One-shot sync from /workspace/metro-raze-art into App/Resources.
# Safe to re-run; never modifies the art source tree.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ART="${METRORAZE_ART:-/workspace/metro-raze-art}"
DST="$ROOT/App/Resources/Art"
ICON_DST="$ROOT/App/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"

if [[ ! -d "$ART" ]]; then
  echo "WARN: art directory missing at $ART — keeping bundled defaults."
  exit 0
fi

mkdir -p "$DST"
for f in palette.json city-spec.json hud-spec.md; do
  if [[ -f "$ART/$f" ]]; then
    cp -f "$ART/$f" "$DST/$f"
    echo "synced $f"
  else
    echo "WARN: missing $ART/$f"
  fi
done

ICON_SRC="$ART/icons/AppIcon-1024.png"
if [[ -f "$ICON_SRC" ]]; then
  mkdir -p "$(dirname "$ICON_DST")"
  cp -f "$ICON_SRC" "$ICON_DST"
  SRC_SHA=$(shasum -a 256 "$ICON_SRC" | awk '{print $1}')
  DST_SHA=$(shasum -a 256 "$ICON_DST" | awk '{print $1}')
  if [[ "$SRC_SHA" != "$DST_SHA" ]]; then
    echo "ERROR: AppIcon SHA mismatch"
    exit 1
  fi
  echo "synced AppIcon-1024.png sha256=$SRC_SHA"
else
  echo "WARN: missing $ICON_SRC"
fi
