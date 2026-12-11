# MetroRaze HUD Spec — 横屏原生 iOS 工业军工风

Target: landscape-only iPhone (reference 852×393 pt = iPhone 15/16 Pro; also verify 932×430, 667×375 SE-class and 1194×834 iPad).
Implementation: SwiftUI overlay hosted above an `MTKView` (the Metal view is never covered by full-screen blur/material). All sizes in **pt**, colors sRGB.
Companion data: `palette.json` (world lighting/materials), `city-spec.json` (zones, spawns, air wall).

---------------------------------------------------------------------------

## 1. Safe area & layout grid

* Always lay out inside `safeAreaLayoutGuide`; HUD margin to safe edge **M = 16 pt** (iPad 24 pt). On iPhone landscape with Dynamic Island the left/right safe insets are ~59 pt, bottom (Home Indicator) ~21 pt — never place touch targets inside the bottom 21 pt inset; decorative frame lines may.
* 12-column × 6-row grid on the safe rectangle. Named regions:

| Region | Position (reference 852×393) | Content |
|---|---|---|
| `TL` top-left | x 75..255, y 16..96 | FPS/frame-time chip, quality switch |
| `TC` top-center | x 306..546, y 8..44 | state banner, compass, air-wall warning (max 36 pt tall) |
| `TR` top-right | x 600..777, y 16..160 | radar mini-map (112 pt ⌀ / 112×112 cut-square) + objective line |
| `LT` left-thumb | x 75..275, y 170..372 | move stick (floating, 140 pt ⌀ zone) + sprint/jump |
| `RT` right-thumb | x 590..777, y 150..372 | fire/missile/detonate cluster |
| `RB` right-bottom strip | x 330..560, y 330..372 | weapon bar (on-foot) / ammo ring row |
| `CTR` center view | x 316..536, y 64..330 | **zero-occlusion zone**: only the crosshair (≤ 48 pt) and transient hit markers may be drawn here |

* Left thumb = locomotion/steer (floating virtual stick, appears where the thumb lands inside `LT`); right thumb = fire & vehicle controls; look/aim = drag anywhere on the right half outside buttons (sensitivity slider in settings).
* Minimum touch target **56 pt**, primary action buttons **72 pt**, ≥ 12 pt gap between targets; hit-test area is extended by 8 pt beyond the visual.
* HUD element opacity: idle 0.85, while the player is aiming/looking (right drag) non-essential widgets drop to 0.45 over 150 ms.

## 2. Color system & typography

Industrial-military: deep gunmetal translucent panels, tactical amber for information, fire-control red for danger/fire, radar teal-green for map/lock, high-contrast white for numbers.

```json hud-tokens
{
  "panel": {"hex": "#0F1419", "alpha": 0.86, "strokeHex": "#5B6670", "strokeWidthPt": 1.0, "cornerChamferPt": 6},
  "backdropWorstCase": ["#FFFFFF", "#F5B57A", "#000000"],
  "text": {
    "primaryWhite": "#F4F6F8",
    "amber": "#FFB000",
    "fireRed": "#FF7A6B",
    "radarTeal": "#3DF2B0",
    "muted": "#A9B4BE",
    "ok": "#5CE68A"
  },
  "graphics": {"fireRedFill": "#E5352B", "amberFill": "#FFB000", "tealFill": "#1FD9A0", "steel": "#5B6670", "cooldownScrim": "#0F1419"},
  "contrastPairs": [
    {"fg": "text.primaryWhite", "min": 7.0, "level": "AAA"},
    {"fg": "text.amber",        "min": 4.5, "level": "AA"},
    {"fg": "text.fireRed",      "min": 4.5, "level": "AA"},
    {"fg": "text.radarTeal",    "min": 7.0, "level": "AAA"},
    {"fg": "text.muted",        "min": 4.5, "level": "AA"},
    {"fg": "text.ok",           "min": 7.0, "level": "AAA"}
  ]
}
```

* **Contrast rule:** every text color is checked against the *worst-case* composite of the panel (alpha 0.86) over a white sky (`#FFFFFF` → effective `#313539`), the sunset horizon (`#F5B57A`) and black. Measured (WCAG 2.1, worst case white backdrop): white **11.4:1** (AAA), amber **6.8:1** (AA, ≥ 4.5), fire red text **4.85:1** (AA), radar teal **8.6:1** (AAA), muted **5.9:1** (AA), ok green **7.7:1** (AAA). `tools/validate.py` recomputes these. Text over the raw 3D view with no panel is forbidden except the crosshair and 24 pt+ bold warnings, which use a 2 pt black 60% outline.
* Never encode state by color alone: pair with icon/shape (e.g. ⚠ + "AIR WALL", locked reticle corners) and text.
* Typography: **SF Mono** (`.monospaced` design) for all numerals — speed, altitude, ammo, FPS — with `monospacedDigit()`; **SF Pro Rounded Semibold** is *not* used; labels use **SF Pro Text Semibold, ALL CAPS, tracking +0.8 pt**.

| Style | Font | Size | Use |
|---|---|---|---|
| `num-xl` | SF Mono Bold | 28 | speed / altitude / ammo main |
| `num-l` | SF Mono Semibold | 20 | secondary numbers |
| `num-s` | SF Mono Medium | 13 | FPS, ms, coordinates |
| `label` | SF Pro Text Semibold caps | 11 (min 11) | captions, unit tags |
| `warn` | SF Pro Display Heavy caps | 24 | critical warnings |

Dynamic Type: labels scale up to `.large` max (clamped), numerals fixed; layout must not reflow.

## 3. Shared components

* **Panel:** chamfered-corner rectangle (6 pt cut on TL/BR), fill `panel` (0.86), 1 pt `steel` stroke, 3 pt amber corner tick on top-left. No blur/`Material`: solid translucent fill only (see §10).
* **Big button (72 pt):** chamfered square 72×72; icon 32 pt + label 11 pt caps under it. States: idle (panel, steel stroke) / pressed (fill `amber` or `fireRed` 100%, icon dark `#0F1419`, scale 0.94, 60 ms ease-out, haptic `.rigid` for fire, `.heavy` for detonate/missile) / cooldown / disabled (alpha 0.4, no haptic).
* **Cooldown mask:** clockwise radial wipe (starts at 12 o'clock) in `cooldownScrim` @ 0.65 alpha over the button; remaining seconds in `num-s` centered when > 0.5 s; ready flash: 1 pt white ring pulse 120 ms.
* **Progress ring:** 4 pt stroke, track `steel` 40%, fill amber (ready: teal).
* **Stick:** base 120 pt ⌀ ring 2 pt `steel` 70%, thumb 56 pt filled `panel`+amber 2 pt ring; deadzone 8 pt; max travel 48 pt; appears where thumb lands in `LT`, fades after 0.3 s release.

## 4. HUD state: On-Foot (步行态)

* **Dynamic crosshair:** center, 4 ticks (each 8 pt long, 2 pt thick, white `#F4F6F8` with black 60% 1 pt outline) with gap `g = 6 + spread×18` pt (spread 0..1 from movement/firing/blast recoil); center dot 2 pt amber. Hit marker: 4 diagonal red `#E5352B` ticks 120 ms; destruction confirm (voxel break) = amber ring 14 pt expanding to 26 pt over 180 ms. Vehicle-enter prompt: crosshair turns teal corners.
* **Weapon bar (`RB`):** 4 slots, each 64 × 56 pt, 8 pt gap, total 280 pt; slot = number tag (`num-s`) + icon (28 pt) + ammo (`num-s`). Active slot: amber 2 pt stroke + 3 pt amber top bar; empty ammo: icon muted + red ammo text.

| Slot | Weapon | Icon | Ammo display | Fire button behaviour |
|---|---|---|---|---|
| 1 | Sledgehammer 大锤 | hammer | ∞ | tap = swing (0.6 s cooldown mask) |
| 2 | Assault Rifle 突击步枪 | rifle | `30/180` | hold = auto fire, ammo ring on button |
| 3 | C4 | charge | `4` | tap = place, then **DETONATE** button becomes active |
| 4 | RPG | tube | `3` | tap = fire, 2.5 s reload ring |

* **Vehicle prompt:** when within 6 m of a tank/fighter: top-center chip `ENTER TANK` / `ENTER FIGHTER` (amber text, 36 pt tall) + a 72 pt `ENTER` button in the `RT` cluster replacing the jump button; haptic `.light`.
* **Detonate button (引爆):** 72 pt, fire red fill border, icon burst; disabled (alpha 0.4) until ≥ 1 C4 placed; pulses amber 1 Hz when armed, counter badge top-right (placed count, 18 pt circle).
* Right cluster layout (`RT`, reference): FIRE 72 pt at (x 700, y 300 center); DETONATE 72 pt at (x 616, y 332); ENTER/SWITCH 56 pt at (x 722, y 214); JUMP 56 pt at (x 640, y 238).
* Also: health bar optional (top-left under FPS), objective line in `TR` (`DESTROY 0 / 5000 VOXELS` num-s).

## 5. HUD state: Tank (坦克态)

* **Main-gun reticle:** center cross with 3 range stadia ticks; ring ⌀ 44 pt with a 1 pt white outline; a 2 pt amber **lead marker** shows predicted impact (ballistic, `y` offset) — rendered with a small black outline. Machine-gun cursor: small teal circle ⌀ 14 pt that follows the coax ray.
* **Hull/turret indicator (TL under FPS, 76 pt square panel):** top-down tank silhouette (hull teal `#1FD9A0` 70%, turret amber arrow) — hull heading fixed up, turret angle rotates; numeric turret bearing `num-s` ("T 037°"). Compass strip in `TC` (200 pt wide, 5° per 10 pt tick, cardinal letters N E S W).
* **Ammo selector & loading ring (RB):** two 64 × 56 pt chips `AP 穿甲` / `HE 高爆` with counts; active has amber stroke; **loading ring** 4 pt around the main fire button: fills clockwise over reload time (AP 2.2 s, HE 3.0 s), fill color amber → teal when ready, 120 ms white flash on ready + haptic `.medium`.
* **Dual fire buttons:** MAIN GUN 72 pt (fire red when pressed) at (x 706, y 296); MG 56 pt at (x 622, y 318) with hold-to-fire; HE/AP toggle 56 pt at (x 724, y 214). Left stick = hull throttle/steer; right-drag = turret/aim.
* **Armor & speed readouts (BL of RT region / `LT` top):** armor bar 140 × 10 pt (teal > 50%, amber 25–50%, red < 25% + blink 2 Hz unless reduce-motion) with `ARMOR 100%` `num-s`; speed `num-xl` `42` + `KM/H` label (max 18 m/s ≈ 65 km/h).
* Damage indicator: 80 pt red arc segments on the screen edge in the hit direction, 0.8 s fade.

## 6. HUD state: Fighter Jet (战机态)

* **Military HUD (green-teal monochrome, `radarTeal` `#3DF2B0` primary, amber for caution):** no panels over the center; all symbols are line-art 1.5 pt with 1 pt black 50% shadow-outline for readability.
  * **Pitch ladder:** horizontal lines every 5° (long every 10° with numbers), width 96 pt, center gap 32 pt; horizon line 160 pt; the ladder rotates with roll; bounded to ±45° display. Flight-path marker (circle ⌀ 12 + 3 stubs) and boresight cross at center.
  * **Speed tape (left, x ≈ 96):** 56 × 180 pt vertical scrolling tape in m/s (labels every 20, `num-s`), current value in a boxed `num-l` readout. **Altitude tape (right, x ≈ 756):** same, in meters above sea level (y), plus a `RA` ground-altitude readout.
  * **Heading:** top strip 180 pt wide in `TC` with ticks every 5° and a caret; bearing text `num-s`.
  * **Air-to-ground missile lock box:** square brackets 56 × 56 pt around the target voxel structure; states: searching (white dashed, 4 Hz scale pulse), **locked** (red `#E5352B` solid + corner ticks + `LOCK` caption + distance `num-s`), out-of-range (muted). Lock time 0.8 s. Off-screen target = amber arrow on screen edge.
  * **Afterburner / throttle bar:** vertical 14 × 120 pt bar left of the right cluster (x 574), 0–100% teal, 100–120% amber (`AB` label) with flame icon, plus `num-s` percent.
* **Buttons:** CANNON 72 pt (hold, red ring ammo `1200`), CRUISE MISSILE 72 pt (tap; missile count badge, 6 s reload mask), RELEASE/BOMB optional 56 pt; throttle up/down 56 pt pair or slider; left stick = pitch/roll (inverted-Y option), right-drag = fine aim.
* **Air-wall warning (返航警告):** distance `d = max(|x−255.5|, |z−255.5|)` (world m). `d ≥ 480`: `TC` chip amber `⚠ RETURN TO BASE  170 M`; `d ≥ 560`: red `⚠ AIR WALL  90 M` + 2 Hz edge vignette (static solid red edge bars when reduce-motion) + audio tone + haptic `.warning`; `d ≥ 650`: banner `AUTO-RETURN` with arc arrow, control assist banks a 150 m radius turn; hard clamp at 820 m. A small teal arrow always points to the city center on the heading strip.
* Takeoff mode: runway centerline guidance chevrons and speed `ROTATE 62 M/S` callout at 62 m/s (runway is 234 m).

## 7. Weapon bar, fire / missile / detonate big buttons

* Sizes: primary FIRE / MAIN GUN / CANNON / MISSILE / DETONATE = **72 pt**; secondary (jump, enter, swap, MG) = **56 pt**. Minimum spacing 12 pt; hit area +8 pt.
* Placement is mirrored via a Settings toggle ("left-handed layout").
* Pressed feedback: fill color change + 0.94 scale + haptic ≤ 16 ms latency; cooldown mask as in §3; ammo-empty = shake 4 pt × 3 (disabled if reduce motion → instead red stroke) + `.error` haptic.
* Accessibility labels: "Fire, button", "Detonate charges, button, 3 placed", etc.

## 8. Quality switch (高 / 中画质开关) & FPS counter

* **Quality switch** in `TL` (below FPS): 2-segment chip 112 × 32 pt, labels `HIGH` / `MED`, tap area 56 pt tall. Selecting posts a `QualityTier` and shows a 1.2 s toast `RENDER: HIGH · 1.0× · SHADOW 96 · BLOOM ON` (muted `num-s`).

| Setting | HIGH | MEDIUM |
|---|---|---|
| Render resolution scale | 1.0× native (cap 2.0M px on iPhone, ~1.0×) | 0.67× native, upscaled (MetalFX spatial if available) |
| Sun shadow ray steps | 96 | 48 (matches `palette.json lighting.sun.softShadow`) |
| Shadow max distance | 320 m | 200 m |
| Voxel AO radius/strength | 4 / 0.65 | 2 / 0.45 |
| Bloom | on, 5 mips, 0.55 | on, 3 mips, 0.35 |
| Reflection (water) steps | 64 | 24 |
| Target FPS | 60 | 60 (fallback 30 lock if p95 > 25 ms) |

  The switch applies on the next frame boundary (no reload); a toast confirms. Auto-suggest: if frame time avg > 22 ms for 5 s on HIGH → amber hint `SWITCH TO MED?` (non-blocking).
* **FPS / frame-time chip:** 112 × 22 pt panel in `TL`, text `60 FPS · 16.4 MS` (`num-s`, white). Thresholds applied to the **FPS number only** (with an additional ⚠ glyph at warn/crit so color is never the only cue):
  * `≥ 55 FPS` (≤ 18.2 ms): `ok` green `#5CE68A`
  * `30–54 FPS` (18.3–33 ms): amber `#FFB000`
  * `< 30 FPS` (> 33 ms): fire red `#FF7A6B` + ⚠
  Updated at 2 Hz (smoothed over 30 frames) to avoid flicker. Toggle in Settings.

## 9. Radar mini-map (雷达小地图)

* Shape: **chamfered square 112 × 112 pt** (14 pt corner cut) in `TR` (alternate: circle ⌀ 112 for fighter mode, 120 pt). Panel fill `panel`, 1 pt `steel` stroke, 4 corner ticks teal. Rotating mode: player-up (default), North-up toggle by tap.
* Scale: whole city 512 × 512 m mapped into the 112 pt square (0.21875 pt/m) in North-up; player-up mode shows a 192 m window (0.583 pt/m), double-tap zooms to full city.
* Static layer (pre-baked texture 256×256 from `city-spec.json` zones): zone outlines 1 pt `tealFill` @ 50%, filled land `#1B2A2E`, river/water `#123A4A`, runway line white 60% and bridge/viaduct line amber; zone tint: CBD `#2C4A52`, Industrial `#4A3A2C`, Airport `#2C3F4A`, Tank Boulevard `#2F4538`.
* Dynamic: player = **teal facing cone** (60° wide, 18 pt long, 40% alpha) + white dot ⌀ 6; own vehicle = shaped glyph (tank = rectangle, fighter = triangle, 10 pt) in amber; **explosion hotspots** (industrial depot chain) = red `#E5352B` pulse rings (radius 4 → 14 pt, 1.2 s, static 8 pt ring when reduce-motion); objective/target voxels = white diamond 6 pt.
* **Air-wall boundary:** when the viewport nears the 650 m limit (fighter), the edge facing it shows a 2 pt amber dashed line (red at `d ≥ 560`) with hatch triangles, outside the city outline.
* Under the map: coordinates `X 255 Z 255 · ALT 004` `num-s` muted; compass letter N on the rim.
* Updates at 15 Hz; static layer is a single textured quad; all dynamic markers batch into ≤ 1 draw.

## 10. Performance & accessibility constraints

* **No realtime `Material` / `UIVisualEffectView` / `.blur()` over the Metal view.** Panels use flat translucent fills only (this is why `panel` alpha is 0.86). Backdrop-dependent blurs would force an extra full-screen copy each frame.
* Draw HUD with as few layers as possible: static chrome in `Canvas`/`drawingGroup()` caches, dynamic values update at ≤ 10 Hz except crosshair/lock box (60 Hz via `TimelineView(.animation)` scoped to that view). Radar & pitch ladder in a single `Canvas`. Avoid per-frame `GeometryReader` re-layouts; never allocate in the render loop.
* Alternative: render critical HUD (crosshair, tapes) with a second tiny Metal pass into the same drawable if SwiftUI overhead exceeds 1 ms/frame (budget: HUD ≤ 1.0 ms CPU, ≤ 0.5 ms GPU on A15).
* **Reduce Motion:** observe `UIAccessibility.isReduceMotionEnabled` (and `UIAccessibility.reduceMotionStatusDidChangeNotification`): disable pulses, screen-edge vignettes, shake, and radar ping animations; replace with static outlines / solid color changes; camera-shake scaling to 0 by default when on.
* **Reduce Transparency / Increase Contrast** (`isReduceTransparencyEnabled`, `UIAccessibility.isDarkerSystemColorsEnabled`): panel alpha → 1.0 and stroke 2 pt.
* VoiceOver: HUD buttons expose labels/hints/values; gameplay is not fully VO-playable, but menus (quality, settings) are. Haptics optional (Settings).
* Color-blind: red/green pairs always have icon/shape redundancy; FPS ok/warn/crit states use ✓/⚠ glyphs; radar friend/foe = shape not color.
* Safe area: respect `ignoresSafeArea` only for the Metal view; HUD views must not.
* Touch: use multi-touch tracking by touch ID; stick and fire buttons can be held simultaneously; reject touches starting in the 20 pt screen-edge band (system gestures) except in `RT`/`LT` buttons.
