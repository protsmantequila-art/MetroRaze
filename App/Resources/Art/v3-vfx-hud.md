# MetroRaze v3.0 — VFX & HUD Spec (v3-vfx-hud.md)

Companion: `test-tower-8f.json`, `demolition-levels.json`, `fp-weapons.json`. Style base: `../palette.json`, `../hud-spec.md` (v1). Colours sRGB `#RRGGBB`, times in seconds, lengths in metres (world) or pt (HUD, reference 852×393 landscape). All values are **defaults**; HIGH/MED differences are in §4. Bloom threshold stays 1.0 (v1 palette); HDR emissive cores are multiplied above 1.0 to bloom.

---

## 1. 结构失稳与垮塌特效

### 1.1 垮前预兆 (1–3 s before collapse)
Starts when the structural solver flags "will fall" (support loss > 35 %) or the first charge group detonates; lead time = `leadTimeSec.default` 2.4 s, clamped 1.0–3.0. Whole-building micro-tilt 0.5° → 3.5°, crack growth, seam dust and low-frequency rumble run simultaneously.

```json collapse-warning
{
 "leadTimeSec": {
  "min": 1.0,
  "max": 3.0,
  "default": 2.4
 },
 "tiltDeg": {
  "start": 0.5,
  "end": 3.5,
  "curve": "0.5 + 3.0*u^2.2, u=(t+lead)/lead",
  "pivot": "hinge edge toward the safe sector, at ground level",
  "stepEvery": "every frame, applied as rigid rotation of the whole building instance"
 },
 "cracks": {
  "widthCm": {
   "start": 2,
   "end": 12
  },
  "spreadMps": {
   "vertical": 3.0,
   "horizontal": 1.5
  },
  "decalHex": "#14161A",
  "edgeHex": "#B8AFA2",
  "startAt": "highest-stress voxels: column/beam joints + core corners",
  "count": "12 -> 60 crack decals"
 },
 "seamDust": {
  "ratePerSec": {
   "start": 40,
   "end": 260
  },
  "sizeM": [
   0.06,
   0.18
  ],
  "lifeSec": 1.2,
  "hex": "#B8AFA2",
  "alpha": [
   0.5,
   0.15
  ],
  "velocityMps": [
   0.2,
   1.0
  ],
  "emit": "along cracks and floor-plate seams"
 },
 "rumble": {
  "beatHz": {
   "start": 1.6,
   "end": 4.0
  },
  "lowFreqHz": 18,
  "cameraShakeM": {
   "start": 0.003,
   "end": 0.025
  },
  "haptic": "UIImpactFeedbackGenerator .soft each beat, .medium last 0.5 s"
 },
 "creak": {
  "note": "metal groan SFX volume 0.2 -> 0.9"
 }
}
```

### 1.2 弯曲钢筋与断裂挂块
Rebar voxels (`#3A424D`) are drawn as thin bars; when the connected voxel is destroyed the bar stretches: stretch < 1.00 straight, 1.00–1.12 plastic bend (min bend radius 0.3 m = 3 bar diameters; cap 6 bends visible per chunk), > 1.25 snaps (end tint `#7A4B32`, 4 sparks `#FFD84A`). A chunk still held only by bars becomes a **hanging chunk** (pendulum, ≤ 25° swing, damping 0.35); it tears a second time when overloaded (see `debris-materials.rebar.hangingChunk`).

### 1.3 碎片材质色值与物理感
Debris is spawned as instanced boxes (no textures). Colours match the tower material table.

```json debris-materials
{
 "glass": {
  "hex": "#CFE8F7",
  "alpha": 0.55,
  "F0": 0.08,
  "roughness": 0.04,
  "shardsPerVoxel": 2,
  "sizeM": [
   0.08,
   0.3
  ],
  "lifeSec": 6,
  "restitution": 0.25,
  "friction": 0.3,
  "sparkleHex": "#FFFFFF"
 },
 "wood": {
  "hex": "#8B6239",
  "stickSizeM": [
   0.05,
   0.05,
   0.4
  ],
  "stickLengthRangeM": [
   0.4,
   0.9
  ],
  "sticksPerVoxel": 3,
  "lifeSec": 10,
  "restitution": 0.2,
  "friction": 0.6
 },
 "brick": {
  "hex": "#9E4736",
  "sizeM": [
   0.2,
   0.1,
   0.1
  ],
  "bricksPerVoxel": 3,
  "lifeSec": 12,
  "restitution": 0.15,
  "friction": 0.7
 },
 "concrete": {
  "hex": "#8E959E",
  "chunkSizeM": [
   0.1,
   0.4
  ],
  "chunksPerVoxel": 1.5,
  "lifeSec": 14,
  "restitution": 0.1,
  "friction": 0.8,
  "dustPerChunk": 2
 },
 "rebar": {
  "hex": "#3A424D",
  "rustEndHex": "#7A4B32",
  "barDiameterM": 0.1,
  "bendRadiusM": 0.3,
  "yieldStretch": 1.0,
  "plasticUntil": 1.12,
  "snapStretch": 1.25,
  "hangingChunk": {
   "maxChunkVoxels": 2000,
   "pendulumFreqHz": "0.55/sqrt(barLengthM)",
   "dampingRatio": 0.35,
   "maxSwingDeg": 25,
   "secondTear": {
    "trigger": "swing speed > 3.5 m/s OR extra load > 1.5x",
    "delaySec": [
     0.4,
     1.2
    ],
    "spawns": "6 rubble pieces + 2 dust puffs"
   }
  }
 }
}
```

### 1.4 贴地扩散尘浪 (Pyroclastic base-surge)
Ground-hugging expanding ring, rendered as 1200 (HIGH) / 600 (MED) camera-facing soft sprites (no volumetric march). Colour by radius: near-source dark grey `#5B5D60` → outer warm sand grey `#B8AFA2`.

```json dust-surge
{
 "initialSpeedMps": 18,
 "speedDecay": "v(t)=18*exp(-t/2.2)",
 "maxRadiusM": 60,
 "rollHeightM": {
  "start": 2,
  "end": 9,
  "riseTimeSec": 4.0
 },
 "curlStrength": 0.6,
 "colorNear": "#5B5D60",
 "colorFar": "#B8AFA2",
 "colorBlend": "by radius/maxRadius, smoothstep",
 "opacity": [
  [
   0,
   0.85
  ],
  [
   1.0,
   0.7
  ],
  [
   2.0,
   0.35
  ],
  [
   5.0,
   0.15
  ],
  [
   9.0,
   0.0
  ]
 ],
 "particleCount": {
  "HIGH": 1200,
  "MED": 600
 },
 "sizeM": [
  1.5,
  5.0
 ],
 "trigger": "ground impact of >= 400 voxels of debris OR collapse of a floor plate; scales with debris voxel mass (x0.3..x1.5)"
}
```

---

## 2. 三大灾难视觉

### 2.1 地震 Earthquake (M5.0 / M7.0 / M9.0)
Camera = low-frequency translation (sin) + high-frequency noise, both × envelope; ground cracks are dark decals plus real voxel removal along crack polylines; dust rises at building bases.

```json earthquake
{
 "tiers": {
  "M5.0": {
   "durationSec": 6,
   "cameraLowFreqHz": 0.8,
   "cameraLowFreqAmpM": 0.02,
   "cameraHighFreqHz": 12,
   "cameraHighFreqAmpM": 0.004,
   "rollDeg": 0.2,
   "crackDecals": 4,
   "crackWidthM": [
    0.05,
    0.15
   ],
   "groundVoxelCrackDepthM": 0.3,
   "baseDustPerSecPer100Voxels": 5,
   "structuralDamagePctPerSecLowFloors": 0.5,
   "haptic": "soft pulses 4 Hz"
  },
  "M7.0": {
   "durationSec": 12,
   "cameraLowFreqHz": 0.5,
   "cameraLowFreqAmpM": 0.08,
   "cameraHighFreqHz": 16,
   "cameraHighFreqAmpM": 0.012,
   "rollDeg": 0.8,
   "crackDecals": 14,
   "crackWidthM": [
    0.1,
    0.4
   ],
   "groundVoxelCrackDepthM": 1.5,
   "baseDustPerSecPer100Voxels": 20,
   "structuralDamagePctPerSecLowFloors": 2.5,
   "haptic": "medium pulses 6 Hz"
  },
  "M9.0": {
   "durationSec": 20,
   "cameraLowFreqHz": 0.3,
   "cameraLowFreqAmpM": 0.25,
   "cameraHighFreqHz": 20,
   "cameraHighFreqAmpM": 0.03,
   "rollDeg": 2.0,
   "crackDecals": 40,
   "crackWidthM": [
    0.2,
    1.2
   ],
   "groundVoxelCrackDepthM": 4.0,
   "baseDustPerSecPer100Voxels": 60,
   "structuralDamagePctPerSecLowFloors": 8.0,
   "haptic": "heavy pulses 8 Hz"
  }
 },
 "envelope": "amp(t)=ampMax*smoothstep(0,0.15*dur)*(1-smoothstep(0.7*dur,dur))",
 "crackDecalHex": "#0B0B0C",
 "crackEdgeHex": "#5A4B3A",
 "baseDustHex": "#B8AFA2",
 "scaling": "camera amplitudes x debug shake slider (0..200%), x0 when Reduce Motion"
}
```

### 2.2 龙卷风 Tornado
Two counter-rotating translucent funnel meshes (inner dark core, outer pale veil) + dust skirt; voxel chunks within the suction radius are lifted spirally, released above 40 m on tangents.

```json tornado
{
 "heightM": 120,
 "baseRadiusM": 6,
 "topRadiusM": 45,
 "innerFunnel": {
  "hex": "#4A5058",
  "alpha": 0.8,
  "rotationRadPerSec": 1.6,
  "meshRings": 24,
  "segments": 32
 },
 "outerFunnel": {
  "hex": "#8D949B",
  "alpha": 0.35,
  "rotationRadPerSec": -0.9,
  "meshRings": 16,
  "segments": 24
 },
 "dustSkirtHex": "#B8AFA2",
 "bandColors": [
  "#2E3338",
  "#4A5058",
  "#6B737B",
  "#8D949B"
 ],
 "suctionRadiusM": 40,
 "tangentialPeakSpeedMps": 55,
 "peakAtRadiusM": 12,
 "spiralRiseMps": 14,
 "translationMps": 6,
 "durationSec": 45,
 "liftedVoxelChunkCap": {
  "HIGH": 600,
  "MED": 300
 },
 "ejectSpeedMps": [
  30,
  60
 ],
 "ejectAboveHeightM": 40,
 "ejectLifeSec": 8,
 "trajectory": "tangent at release point + 25% outward + upward component 0.3; gravity afterwards"
}
```

### 2.3 陨石雨 Meteor Shower
Incandescent core `#FFF6D6` → flame `#FF6A1A` → black smoke trail; impact = white flash + expanding screen-space distortion ring + crater (palette material id 16 `#1A1816`).

```json meteor
{
 "count": 12,
 "spanSec": 8,
 "entry": {
  "angleFromHorizontalDeg": [
   55,
   70
  ],
  "speedMps": 220
 },
 "radiusM": [
  0.6,
  1.8
 ],
 "fireball": {
  "coreHex": "#FFF6D6",
  "flameHex": "#FF6A1A",
  "smokeHex": "#2B2724",
  "gradient": "core->flame->smoke over 40 m trail, alpha 1->0",
  "trailLengthM": 40,
  "emissiveBloom": "drives Bloom threshold 1.0 (HDR core x8)"
 },
 "impact": {
  "flashHex": "#FFFFFF",
  "flashDecaySec": 0.18,
  "shockwaveRing": {
   "startRadiusM": 1,
   "maxRadiusM": 28,
   "speedMps": 120,
   "thicknessM": [
    1.0,
    3.0
   ],
   "distortionStrength": [
    0.015,
    0.0
   ],
   "decaySec": 0.6,
   "tintHex": "#FFD9A0"
  },
  "craterRadiusM": 5,
  "craterDepthM": 2.5,
  "craterVoxelMaterialId": 16,
  "craterHex": "#1A1816",
  "ejectaChunks": 80,
  "ejectaSpeedMps": [
   10,
   30
  ],
  "blastDamageHpAtCenter": 300,
  "blastRadiusM": 12
 }
}
```

---

## 3. v3.0 新增 HUD 入口防重叠布局规范

All coordinates are **pt in the reference content box** x 75..777, y 8..372 (iPhone 16 Pro landscape 852×393 minus Dynamic-Island/safe insets and 16 pt margin). Anchors: elements with x < 426 pin to the **left safe edge** (offset = x−75), x > 426 pin to the **right safe edge** (offset from 777), centre items pin to the screen centre. On narrower screens (iPhone SE 667×375): uniform scale s = contentWidth/702 (min 0.88); on iPad (1194×834) margin 24 pt and no scaling (anchors only). Amendments to v1: tank/foot `TC` banner is now 220 pt wide (x 316..536); `CTR` zero-occlusion zone is **x 316..536, y 64..316** (bottom raised to the weapon-bar top at y 316); objective line moved to under the radar (x 665..777); JUMP / free-cam-up button moved to x 600..656, y 200..256 (v1 rect overlapped FIRE by 4 pt).

### 3.1 总览 (reference map)
```
 x:75        163      303 316          536 552      652 665       777
 y:16  [FPS][VEH][DIS]    [  TC banner  ]   [SLO][FRE]    [   RADAR   ]
       [QUAL]                               [REP][RST]    [  112x112  ]
 y:80  [hull] [ LEFT DRAWER 140x218 ]       [DBG][STP]     objective
             (one of VEH/DIS/DBG)    CTR      (toolbar)
 y:170 stick zone (soft)          zero-occlusion              [ENTER]
 y:210                             x316-536,y64-316  [JUMP]
 y:264                                                  [FIRE 72]
 y:316       [ weapon bar 280x56 ]   [DET 72]
```
* **Zero-occlusion:** no v3 element intersects `CTR`; the right-bottom primary button (FIRE/MAIN GUN/CANNON, 72 pt at x 664..736, y 264..336) is never overlapped — v3 only *reuses its slot* (CONFIRM / EXIT) when FIRE is hidden.
* Gaps: visual gap ≥ 8 pt between any v3 element and any other element (actual ≥ 12 pt except entry_dis→TC banner 9 pt); hit areas never overlap.

### 3.2 载具召唤按钮 / 面板 (VEH)
* Button `entry_veh` 48×48 at (199,16), icon tank+jet, **foot state only**; label `VEH` (11 pt caps). Hit 56×56.
* Panel `drawer_vehicle` = left drawer (163,86) 140×218: header `VEHICLE SUPPORT` (11 pt), two cards 128×84: `TANK` (icon, cooldown **45 s**, `DEPLOY`) and `FIGHTER` (cooldown **90 s**). Card states: ready (amber 2 pt stroke) / cooldown (radial wipe + seconds `num-s`) / active (teal check; max 1 each) . Footer hint 11 pt: `TAP CARD · AIM · CONFIRM`.
* Flow: tap card → drawer closes → **placement mode**: world preview ring on the ground at the crosshair hit (tank 8 m ring / fighter 40×12 m runway strip; valid `#3DF2B0`, invalid `#FF7A6B`), banner in `TC`: `PLACE TANK`; `placement_confirm` (72 pt, FIRE slot, label `CONFIRM`) and `placement_cancel` (56 pt, ENTER slot). Confirm → 2.0 s call-in (smoke flare + drop), cooldown starts.

### 3.3 灾难召唤面板 (DIS)
* Button `entry_dis` 48×48 at (259,16), foot + tank states; icon storm; hit 56×56.
* Panel `drawer_disaster` (same slot, 140×218): header `DISASTER`; `dis_quake_segment` 128×44 segmented control **M5.0 | M7.0 | M9.0** (3 × 42.7 pt); `dis_tornado` 128×44; `dis_meteor` 128×44; `dis_stop` 128×44 red (`STOP ALL`, immediate, no confirm).
* Tap = arm → placement mode as in 3.2 (epicentre/centre/impact-zone ring at crosshair; tornado ring 40 m, meteor 60 m, quake epicentre cross + radius label). M-tier tap sets the tier, second tap on the segment arms it.
* While any disaster runs, toolbar slot `tb_stop` (608,134) is visible (red, pulses 1 Hz unless Reduce Motion) as a one-tap **STOP** from anywhere.

### 3.4 快捷工具栏 (right of TC, left of radar)
2 × 3 grid, buttons 44×44 visual, 12 pt gaps, hit 56×56 (touching, never overlapping), at x 552 / 608, y 22 / 78 / 134. Panel fill `#0F1419` @0.86, 1 pt `#5B6670` stroke, icon 24 pt; active = amber `#FFB000` fill + dark icon.

| Slot | id | Behaviour |
|---|---|---|
| (552,22) | `tb_slowmo` | tap cycles time scale **1.0x → 0.5x → 0.25x → 1.0x**; label shows current (`1.0x`); physics+VFX scale together, camera/HUD real-time |
| (608,22) | `tb_freecam` | toggles **Free Cam**: left stick moves, right-drag looks, `freecam_up` (JUMP slot) / `freecam_down` (ENTER slot), `freecam_exit` replaces FIRE; player frozen |
| (552,78) | `tb_replay` | **Replay** last collapse (records 15 s ring buffer of voxel events): `replay_scrubber` (x 286..566, y 316..372) replaces the weapon bar: play/pause, scrub, speed 0.25x/0.5x/1x; `replay_exit` replaces FIRE |
| (608,78) | `tb_reset` | **Reset** city: **long-press 0.8 s** (progress ring) to confirm, haptic `.heavy`; restores voxels, charges, disasters |
| (552,134) | `tb_debug` | opens `drawer_debug` |
| (608,134) | `tb_stop` | visible only while a disaster is active (3.3) |

### 3.5 可折叠实时调试面板 (DBG) 与互斥规则
* Default **collapsed**. `drawer_debug` = same left-drawer slot (163,86) 140×218 translucent (`#0F1419` @0.78 so the world stays visible), never touches `CTR`. Header `DEBUG` + `RESET DEFAULTS` text button.
* Sliders (row 128×44, pitch 48, label 11 pt + value `num-s`, track 4 pt, thumb 28 pt), changes apply live and persist: **震屏强度 0~200%** (default 100, step 5), **尘土量 0~200%** (100, step 5), **坍塌延迟 0~3.0 s** (default 0.0, step 0.1; extra delay between detonation and structural release), **碎块上限 200~3000** (default 1500, step 100; clamped to §4 table).
* **互斥展开规则:** the three drawers share ONE rectangle (`exclusiveOverlays`, maxOpen = 1). Opening another closes the current one (120 ms); auto-collapse 5 s after the last touch inside; tapping outside closes; entering placement / Replay / Free Cam closes all. Placement/Replay/Free Cam *slot replacements* (CONFIRM, EXIT, scrubber…) reuse the exact rects of FIRE / ENTER / JUMP / weapon bar and are mutually exclusive with them (`group` field).
* The floating move-stick keeps working outside the drawer rect while a drawer is open; touches that start inside the drawer belong to the drawer.
* Fighter state: VEH/DIS hidden (flight); toolbar + DBG available; v1 fighter widgets must stay out of x 546..658, y 16..184 and x 163..303, y 86..304 (reserved).
* Reduce Motion: no pulses, no cross-fades, camera shake scale forced to 0 (slider ignored); Reduce Transparency: drawer alpha 1.0.

Machine-readable layout (validated by `validate_v3.py`: inside safe box, no overlap per state, v3 gap ≥ 8, hit ≥ 56 (panel ≥ 42×44), CTR clear, drawers exclusive):

```json hud-layout-v3
{
 "referenceScreenPt": [
  852,
  393
 ],
 "content": [
  75,
  8,
  777,
  372
 ],
 "zones": {
  "CTR": [
   316,
   64,
   220,
   252
  ],
  "stickSoft": [
   75,
   170,
   200,
   202
  ]
 },
 "states": [
  "foot",
  "tank",
  "fighter"
 ],
 "elements": [
  {
   "id": "fps_chip",
   "rect": [
    75,
    16,
    112,
    22
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v1"
  },
  {
   "id": "quality_switch",
   "rect": [
    75,
    42,
    112,
    32
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v1"
  },
  {
   "id": "hull_indicator",
   "rect": [
    75,
    80,
    76,
    76
   ],
   "states": [
    "tank"
   ],
   "origin": "v1"
  },
  {
   "id": "tc_banner",
   "rect": [
    316,
    8,
    220,
    36
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v1"
  },
  {
   "id": "radar",
   "rect": [
    665,
    16,
    112,
    112
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v1"
  },
  {
   "id": "objective_line",
   "rect": [
    665,
    132,
    112,
    20
   ],
   "states": [
    "foot",
    "tank"
   ],
   "origin": "v1"
  },
  {
   "id": "weapon_bar",
   "rect": [
    286,
    316,
    280,
    56
   ],
   "states": [
    "foot",
    "tank"
   ],
   "origin": "v1",
   "group": "slotBottom"
  },
  {
   "id": "fire_btn",
   "rect": [
    664,
    264,
    72,
    72
   ],
   "states": [
    "foot"
   ],
   "origin": "v1",
   "group": "slotFire"
  },
  {
   "id": "main_gun",
   "rect": [
    670,
    260,
    72,
    72
   ],
   "states": [
    "tank"
   ],
   "origin": "v1",
   "group": "slotFire"
  },
  {
   "id": "cannon_btn",
   "rect": [
    664,
    264,
    72,
    72
   ],
   "states": [
    "fighter"
   ],
   "origin": "v1",
   "group": "slotFire"
  },
  {
   "id": "detonate_btn",
   "rect": [
    580,
    296,
    72,
    72
   ],
   "states": [
    "foot"
   ],
   "origin": "v1",
   "group": "slotDetonate"
  },
  {
   "id": "missile_btn",
   "rect": [
    580,
    296,
    72,
    72
   ],
   "states": [
    "fighter"
   ],
   "origin": "v1",
   "group": "slotDetonate"
  },
  {
   "id": "mg_btn",
   "rect": [
    594,
    290,
    56,
    56
   ],
   "states": [
    "tank"
   ],
   "origin": "v1"
  },
  {
   "id": "enter_btn",
   "rect": [
    694,
    186,
    56,
    56
   ],
   "states": [
    "foot"
   ],
   "origin": "v1",
   "group": "slotEnter"
  },
  {
   "id": "ammo_toggle",
   "rect": [
    696,
    186,
    56,
    56
   ],
   "states": [
    "tank"
   ],
   "origin": "v1",
   "group": "slotEnter"
  },
  {
   "id": "jump_btn",
   "rect": [
    600,
    200,
    56,
    56
   ],
   "states": [
    "foot"
   ],
   "origin": "v1",
   "group": "slotJump"
  },
  {
   "id": "entry_veh",
   "rect": [
    199,
    16,
    48,
    48
   ],
   "states": [
    "foot"
   ],
   "origin": "v3",
   "interactive": true,
   "cls": "entry",
   "hit": [
    195,
    12,
    56,
    56
   ]
  },
  {
   "id": "entry_dis",
   "rect": [
    259,
    16,
    48,
    48
   ],
   "states": [
    "foot",
    "tank"
   ],
   "origin": "v3",
   "interactive": true,
   "cls": "entry",
   "hit": [
    255,
    12,
    56,
    56
   ]
  },
  {
   "id": "tb_slowmo",
   "rect": [
    552,
    22,
    44,
    44
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v3",
   "interactive": true,
   "cls": "toolbar",
   "hit": [
    546,
    16,
    56,
    56
   ]
  },
  {
   "id": "tb_freecam",
   "rect": [
    608,
    22,
    44,
    44
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v3",
   "interactive": true,
   "cls": "toolbar",
   "hit": [
    602,
    16,
    56,
    56
   ]
  },
  {
   "id": "tb_replay",
   "rect": [
    552,
    78,
    44,
    44
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v3",
   "interactive": true,
   "cls": "toolbar",
   "hit": [
    546,
    72,
    56,
    56
   ]
  },
  {
   "id": "tb_reset",
   "rect": [
    608,
    78,
    44,
    44
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v3",
   "interactive": true,
   "cls": "toolbar",
   "hit": [
    602,
    72,
    56,
    56
   ]
  },
  {
   "id": "tb_debug",
   "rect": [
    552,
    134,
    44,
    44
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v3",
   "interactive": true,
   "cls": "toolbar",
   "hit": [
    546,
    128,
    56,
    56
   ]
  },
  {
   "id": "tb_stop",
   "rect": [
    608,
    134,
    44,
    44
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v3",
   "interactive": true,
   "cls": "toolbar",
   "hit": [
    602,
    128,
    56,
    56
   ]
  },
  {
   "id": "drawer_vehicle",
   "rect": [
    163,
    86,
    140,
    218
   ],
   "states": [
    "foot"
   ],
   "origin": "v3",
   "group": "leftDrawer"
  },
  {
   "id": "drawer_disaster",
   "rect": [
    163,
    86,
    140,
    218
   ],
   "states": [
    "foot",
    "tank"
   ],
   "origin": "v3",
   "group": "leftDrawer"
  },
  {
   "id": "drawer_debug",
   "rect": [
    163,
    86,
    140,
    218
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v3",
   "group": "leftDrawer"
  },
  {
   "id": "veh_card_tank",
   "rect": [
    169,
    112,
    128,
    84
   ],
   "states": [
    "foot"
   ],
   "origin": "v3",
   "parent": "drawer_vehicle",
   "interactive": true,
   "cls": "panel",
   "hit": [
    169,
    112,
    128,
    84
   ]
  },
  {
   "id": "veh_card_fighter",
   "rect": [
    169,
    200,
    128,
    84
   ],
   "states": [
    "foot"
   ],
   "origin": "v3",
   "parent": "drawer_vehicle",
   "interactive": true,
   "cls": "panel",
   "hit": [
    169,
    200,
    128,
    84
   ]
  },
  {
   "id": "dis_quake_segment",
   "rect": [
    169,
    112,
    128,
    44
   ],
   "states": [
    "foot",
    "tank"
   ],
   "origin": "v3",
   "parent": "drawer_disaster",
   "interactive": true,
   "cls": "panel",
   "hit": [
    169,
    112,
    128,
    44
   ]
  },
  {
   "id": "dis_tornado",
   "rect": [
    169,
    160,
    128,
    44
   ],
   "states": [
    "foot",
    "tank"
   ],
   "origin": "v3",
   "parent": "drawer_disaster",
   "interactive": true,
   "cls": "panel",
   "hit": [
    169,
    160,
    128,
    44
   ]
  },
  {
   "id": "dis_meteor",
   "rect": [
    169,
    208,
    128,
    44
   ],
   "states": [
    "foot",
    "tank"
   ],
   "origin": "v3",
   "parent": "drawer_disaster",
   "interactive": true,
   "cls": "panel",
   "hit": [
    169,
    208,
    128,
    44
   ]
  },
  {
   "id": "dis_stop",
   "rect": [
    169,
    256,
    128,
    44
   ],
   "states": [
    "foot",
    "tank"
   ],
   "origin": "v3",
   "parent": "drawer_disaster",
   "interactive": true,
   "cls": "panel",
   "hit": [
    169,
    256,
    128,
    44
   ]
  },
  {
   "id": "dbg_slider_shake",
   "rect": [
    169,
    112,
    128,
    44
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v3",
   "parent": "drawer_debug",
   "interactive": true,
   "cls": "panel",
   "hit": [
    169,
    112,
    128,
    44
   ]
  },
  {
   "id": "dbg_slider_dust",
   "rect": [
    169,
    160,
    128,
    44
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v3",
   "parent": "drawer_debug",
   "interactive": true,
   "cls": "panel",
   "hit": [
    169,
    160,
    128,
    44
   ]
  },
  {
   "id": "dbg_slider_delay",
   "rect": [
    169,
    208,
    128,
    44
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v3",
   "parent": "drawer_debug",
   "interactive": true,
   "cls": "panel",
   "hit": [
    169,
    208,
    128,
    44
   ]
  },
  {
   "id": "dbg_slider_debris",
   "rect": [
    169,
    256,
    128,
    44
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v3",
   "parent": "drawer_debug",
   "interactive": true,
   "cls": "panel",
   "hit": [
    169,
    256,
    128,
    44
   ]
  },
  {
   "id": "placement_confirm",
   "rect": [
    664,
    264,
    72,
    72
   ],
   "states": [
    "foot",
    "tank"
   ],
   "origin": "v3",
   "group": "slotFire",
   "interactive": true,
   "cls": "primary",
   "hit": [
    664,
    264,
    72,
    72
   ]
  },
  {
   "id": "placement_cancel",
   "rect": [
    694,
    186,
    56,
    56
   ],
   "states": [
    "foot",
    "tank"
   ],
   "origin": "v3",
   "group": "slotEnter",
   "interactive": true,
   "cls": "secondary",
   "hit": [
    694,
    186,
    56,
    56
   ]
  },
  {
   "id": "replay_scrubber",
   "rect": [
    286,
    316,
    280,
    56
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v3",
   "group": "slotBottom",
   "interactive": true,
   "cls": "secondary",
   "hit": [
    286,
    316,
    280,
    56
   ]
  },
  {
   "id": "replay_exit",
   "rect": [
    664,
    264,
    72,
    72
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v3",
   "group": "slotFire",
   "interactive": true,
   "cls": "primary",
   "hit": [
    664,
    264,
    72,
    72
   ]
  },
  {
   "id": "freecam_exit",
   "rect": [
    664,
    264,
    72,
    72
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v3",
   "group": "slotFire",
   "interactive": true,
   "cls": "primary",
   "hit": [
    664,
    264,
    72,
    72
   ]
  },
  {
   "id": "freecam_up",
   "rect": [
    600,
    200,
    56,
    56
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v3",
   "group": "slotJump",
   "interactive": true,
   "cls": "secondary",
   "hit": [
    600,
    200,
    56,
    56
   ]
  },
  {
   "id": "freecam_down",
   "rect": [
    694,
    186,
    56,
    56
   ],
   "states": [
    "foot",
    "tank",
    "fighter"
   ],
   "origin": "v3",
   "group": "slotEnter",
   "interactive": true,
   "cls": "secondary",
   "hit": [
    694,
    186,
    56,
    56
   ]
  }
 ],
 "exclusiveOverlays": {
  "maxOpen": 1,
  "members": [
   "drawer_vehicle",
   "drawer_disaster",
   "drawer_debug"
  ],
  "policy": "opening one closes the open one (120 ms cross-fade); entering placement/replay/freecam closes all"
 },
 "debugSliders": [
  {
   "id": "shake",
   "min": 0,
   "max": 200,
   "unit": "%",
   "default": 100,
   "step": 5
  },
  {
   "id": "dust",
   "min": 0,
   "max": 200,
   "unit": "%",
   "default": 100,
   "step": 5
  },
  {
   "id": "collapseDelay",
   "min": 0,
   "max": 3.0,
   "unit": "s",
   "default": 0.0,
   "step": 0.1
  },
  {
   "id": "debrisCap",
   "min": 200,
   "max": 3000,
   "unit": "pcs",
   "default": 1500,
   "step": 100
  }
 ]
}
```

---

## 4. 粒子预算

Hard caps (all systems share `total`; each frame the emitter priority order is: collapse dust > debris > quake > tornado > meteor > seam dust). Bloom: threshold 1.0, intensity 0.55 HIGH / 0.35 MED (v1); meteor/laser/explosion HDR cores up to ×8.

```json particle-budget
{
 "HIGH": {
  "total": 4800,
  "collapseDust": 1200,
  "debris": 1500,
  "warningSeam": 260,
  "quake": 500,
  "tornado": 900,
  "meteor": 640,
  "hudSprites": 0
 },
 "MED": {
  "total": 2400,
  "collapseDust": 600,
  "debris": 800,
  "warningSeam": 120,
  "quake": 250,
  "tornado": 450,
  "meteor": 320,
  "hudSprites": 0
 },
 "note": "total is a cap shared by all systems; lowest-priority systems (seam dust, ejecta) are culled first; debris cap is the debug slider (200~3000) clamped to this table"
}
```
