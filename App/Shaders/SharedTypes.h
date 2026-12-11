//
//  SharedTypes.h — MetroRaze CPU/GPU shared layout (16-byte aligned, no float3).
//  Included by Swift via MetroRaze-Bridging-Header.h and by every .metal file.
//  v3.0: runtime voxel grid (dual scene: 1 m metropolis / 10 cm demolition field),
//        3-level DDA (16^3 macro -> 4^3 coarse -> voxel), r8Uint voxel = 6-bit material + 2-bit crack,
//        camera-space first-person viewmodel, tornado vortex in the particle sim.
//
#ifndef METRORAZE_SHARED_TYPES_H
#define METRORAZE_SHARED_TYPES_H

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#define MR_FLOAT4   metal::float4
#define MR_FLOAT4X4 metal::float4x4
#define MR_UINT     uint32_t
#define MR_INT      int32_t
#else
#include <simd/simd.h>
#include <stdint.h>
#define MR_FLOAT4   simd_float4
#define MR_FLOAT4X4 simd_float4x4
#define MR_UINT     uint32_t
#define MR_INT      int32_t
#endif

// ---- Scene grids (runtime: FrameUniforms.gridDims carries the live dims + voxel size) -------------
// Scene 2 "metropolis": 512 x 128 x 512 @ 1.0 m.
#define MR_CITY_X         512
#define MR_CITY_Y         128
#define MR_CITY_Z         512
#define MR_CITY_VOXEL_M   1.0f
// Scene 1 "demolition field" (default launch): 256 x 320 x 256 @ 0.10 m (B tier),
// 384 x 320 x 384 when physicalMemory >= 8 GB or an M-series iPad (A tier).
#define MR_DEMO_X         256
#define MR_DEMO_Y         320
#define MR_DEMO_Z         256
#define MR_DEMO_X_HI      384
#define MR_DEMO_Z_HI      384
#define MR_DEMO_VOXEL_M   0.10f
#define MR_GRID_MAX_X     512
#define MR_GRID_MAX_Y     320
#define MR_GRID_MAX_Z     512
// Legacy aliases (1 m city) kept for tools that read the v2 token.
#define MR_WORLD_X        MR_CITY_X
#define MR_WORLD_Y        MR_CITY_Y
#define MR_WORLD_Z        MR_CITY_Z

// Hierarchical occupancy: coarse 4^3 bricks + macro 16^3 regions (both exclude the ground layer,
// which is resolved analytically by the ground-top plane in FrameUniforms.gridInfo.x).
#define MR_BRICK          4
#define MR_MACRO          16
#define MR_MACRO_IN_BRICKS 4
#define MR_GROUND_Y       4      // city ground voxel layer (top surface at y = 5.0 m)
#define MR_WATER_Y        4.0f   // city analytic water plane
#define MR_DEMO_GROUND_TOP_M 1.0f // demolition field: ground voxels y 0..9, top at 1.0 m

// Voxel byte layout: low 6 bits material id, high 2 bits crack / damage level (0..3).
#define MR_MAT_MASK       63u
#define MR_CRACK_SHIFT    6u
#define MR_MAX_MATERIALS  64
#define MR_MAX_LIGHTS     16
#define MR_MAX_EMITTERS   96
#define MR_PARTICLE_COUNT 32768
#define MR_MAX_ENTITIES   2048
#define MR_MAX_VIEWMODEL  96
#define MR_BLOOM_LEVELS   5
#define MR_FRAMES_IN_FLIGHT 3

// Material IDs 1..16 — must match /workspace/metro-raze-art/palette.json.
#define MR_MAT_AIR           0
#define MR_MAT_ASPHALT       1
#define MR_MAT_SIDEWALK      2
#define MR_MAT_CONCRETE      3
#define MR_MAT_GLASS         4
#define MR_MAT_STEEL         5
#define MR_MAT_BRICK         6
#define MR_MAT_OFFICE        7
#define MR_MAT_NEON          8
#define MR_MAT_WOOD          9
#define MR_MAT_HVAC          10
#define MR_MAT_GRASS         11
#define MR_MAT_VIADUCT       12
#define MR_MAT_OILDRUM       13
#define MR_MAT_GASTANK       14
#define MR_MAT_STREETLIGHT   15
#define MR_MAT_SCORCH        16
// Engine-internal ids (17..28).
#define MR_MAT_WATER         17
#define MR_MAT_BEDROCK       18
#define MR_MAT_PAINT_RED     19
#define MR_MAT_PAINT_BLUE    20
#define MR_MAT_PAINT_YELLOW  21
#define MR_MAT_PAINT_WHITE   22
#define MR_MAT_PAINT_GREEN   23
#define MR_MAT_FOLIAGE       24
#define MR_MAT_NEON_CYAN     25
#define MR_MAT_LAMP_WARM     26
#define MR_MAT_NEON_RED      27
#define MR_MAT_EARTH         28
// v3.0 (GL-8 + 10 cm test tower). Logical tower ids 101..114 (test-tower-8f.json) map to 30 + (id-101)
// except rebar which is 30 and glass_curtain which is 34 (pane glass).
#define MR_MAT_GLASS_PLAIN   29   // vehicle windows / bus shelters: no window-grid pattern (GL-8)
#define MR_MAT_REBAR         30   // 101 rebar_steel
#define MR_MAT_GLASS_SHARD   31   // fallen glass fragments (GL-7: never re-baked as pane glass)
#define MR_MAT_CONC_CORE     32   // 102 concrete_core
#define MR_MAT_CONC_SKIN     33   // 103 concrete_skin
#define MR_MAT_GLASS_CURTAIN 34   // 104 glass_curtain (1 voxel = 1 pane, 10 cm)
#define MR_MAT_WIN_FRAME     35   // 105 window_frame
#define MR_MAT_BRICK_PART    36   // 106 brick_partition
#define MR_MAT_WOOD_FLOOR    37   // 107 wood_floor
#define MR_MAT_WOOD_FURN     38   // 108 wood_furniture
#define MR_MAT_TRIM          39   // 109 exterior_trim
#define MR_MAT_DRUM          40   // 110 oil_drum (chain reaction)
#define MR_MAT_PIPE          41   // 111 water_pipe (burst jets)
#define MR_MAT_EBOX          42   // 112 electrical_box (sparks)
#define MR_MAT_WIRE          43   // 113 electrical_wire
#define MR_MAT_ROOF_HVAC     44   // 114 roof_hvac
#define MR_MAT_RUBBLE        45   // baked concrete rubble
#define MR_MAT_BRICK_LOOSE   46   // baked loose bricks
#define MR_MAT_WOOD_PLANK    47   // baked wood strips
#define MR_MAT_PAVING        48   // demolition-field apron paving
#define MR_MAT_COUNT         49

#define MR_FLAG_REFLECTIONS  1u
#define MR_FLAG_HARDWARE_RT  2u
#define MR_FLAG_AO           4u
#define MR_FLAG_SOFT_SHADOW  8u
#define MR_FLAG_TRANSMISSION 16u   // real glass transmission ray (HIGH tier)

#define MR_BUF_FRAME      0
#define MR_BUF_MATERIALS  1
#define MR_BUF_LIGHTS     2
#define MR_BUF_ENTITIES   3
#define MR_BUF_ACCEL      4
#define MR_BUF_PARTICLES  5
#define MR_BUF_EMITTERS   6
#define MR_BUF_SIM        7
#define MR_BUF_PARAMS     8
#define MR_BUF_VERTICES   9
#define MR_BUF_LUMA       10

#define MR_TEX_VOXELS     0
#define MR_TEX_COARSE     1
#define MR_TEX_COLOR      2
#define MR_TEX_DEPTH      3
#define MR_TEX_WATER      4
#define MR_TEX_MACRO      5

// Entity shading patterns (EntityInstanceGPU.material.w)
#define MR_PAT_PLAIN      0
#define MR_PAT_ERA        1
#define MR_PAT_TRACK      2
#define MR_PAT_STRIPES    3
#define MR_PAT_CANOPY     4
#define MR_PAT_FLAME      5
#define MR_PAT_CAMO       6
#define MR_PAT_LENS       7
#define MR_PAT_BEAM       8
#define MR_PAT_DEBRIS     9
#define MR_PAT_WHEEL      10
#define MR_PAT_NAVLIGHT   11
#define MR_PAT_SLEEVE     12
#define MR_PAT_REBAR      13   // bent exposed rebar segment
#define MR_PAT_GLASSY     14   // falling glass / vehicle glass (fresnel + sky)
#define MR_PAT_METEOR     15   // incandescent meteor head
#define MR_PAT_RING       16   // pulsing warning ring / placement ghost
#define MR_PAT_CONCRETE   17   // falling structural chunk (aggregate + cracks)
#define MR_PAT_WOODGRAIN  18
#define MR_PAT_BRICKWORK  19
#define MR_PAT_FUNNEL     20   // tornado funnel shell

// Particle kinds (ParticleGPU.params.y / EmitterGPU.kind) — v2 ids 0..3 unchanged.
#define MR_PK_DEBRIS      0   // solid fine fragments (concrete grit, brick bits)
#define MR_PK_SPARK       1
#define MR_PK_SMOKE       2
#define MR_PK_FIRE        3
#define MR_PK_WATER       4   // pipe-burst jets, splashes
#define MR_PK_GLASS       5   // glass shards / glass rain (sparkle)
#define MR_PK_SURGE       6   // ground-hugging dust wave
#define MR_PK_FUNNEL      7   // tornado funnel dust (vortex driven)

typedef struct {
    MR_FLOAT4X4 viewProj;
    MR_FLOAT4X4 invViewProj;
    MR_FLOAT4X4 viewmodelProj;   // camera-space projection for the first-person weapon (near 0.02, fov 55)
    MR_FLOAT4X4 camToWorld;      // camera basis (right, up, back, pos) for viewmodel lighting
    MR_FLOAT4   cameraPos;       // xyz, w = time (s)
    MR_FLOAT4   camForward;      // xyz unit view forward, w = projScale
    MR_FLOAT4   sunDir;          // toward sun (normalized), w = intensity
    MR_FLOAT4   sunColor;        // linear rgb, w = penumbra cone (rad)
    MR_FLOAT4   skyZenith;       // linear rgb, w = exposure
    MR_FLOAT4   skyHorizon;      // linear rgb, w = flat ambient (legacy)
    MR_FLOAT4   groundColor;     // hemisphere ground rgb, w = water plane y (m, < -100 = no water)
    MR_FLOAT4   ambientSky;      // hemisphere sky rgb, w = hemisphere intensity
    MR_FLOAT4   fogParams;       // density, heightFalloff, maxDist, sunScatterBoost
    MR_FLOAT4   resolution;      // w, h, 1/w, 1/h
    MR_FLOAT4   shake;           // x,y unused (rotation-only shake lives in GameSession), z = flash, w = dusk
    MR_FLOAT4   lookParams;      // pixelAngle (rad/px), aoStrength, detailFadeDist, highQuality (1/0)
    MR_FLOAT4   shadowParams;    // shadowMaxDist, bias, contactSamples, bevelMaxDist
    MR_FLOAT4   gridDims;        // voxel count x, y, z, w = voxel size (m)
    MR_FLOAT4   gridInfo;        // x = ground top (m), y = water y (m), z = scene (0 city / 1 demo), w = roads (1/0)
    MR_UINT     frameIndex;
    MR_UINT     flags;
    MR_UINT     lightCount;
    MR_UINT     entityCount;
    MR_UINT     shadowSamples;
    MR_UINT     maxSteps;
    MR_UINT     reflectionSteps;
    MR_UINT     waterReflectSteps;
    MR_UINT     viewmodelStart;  // instances >= this index are camera-space viewmodel boxes
    MR_UINT     transmissionSteps;
    MR_UINT     padding0;
    MR_UINT     padding1;
} FrameUniforms;

typedef struct {
    MR_FLOAT4 albedo;    // linear rgb, w roughness
    MR_FLOAT4 props;     // metal, reflectivity, emissiveStrength, colorJitter
    MR_FLOAT4 emissive;  // linear rgb, w hardness/hp
} MaterialGPU;

typedef struct {
    MR_FLOAT4 positionRadius;
    MR_FLOAT4 colorIntensity;
} PointLightGPU;

typedef struct {
    MR_FLOAT4X4 model;     // includes the box scale (unit cube -0.5..0.5)
    MR_FLOAT4   color;     // linear albedo rgb, w alpha-ish (1)
    MR_FLOAT4   material;  // metal, rough, reflect, pattern id (MR_PAT_*)
    MR_FLOAT4   emissive;  // linear rgb * intensity, w = pattern parameter
} EntityInstanceGPU;

typedef struct {
    MR_FLOAT4 positionLife;
    MR_FLOAT4 velocityMax;
    MR_FLOAT4 color;
    MR_FLOAT4 params; // size, kind, drag, buoyancy
} ParticleGPU;

typedef struct {
    MR_FLOAT4 originRadius;
    MR_FLOAT4 velocitySpread;
    MR_FLOAT4 color;
    MR_FLOAT4 sizeLife;
    MR_UINT   start;
    MR_UINT   count;
    MR_UINT   kind;
    MR_UINT   seed;
} EmitterGPU;

typedef struct {
    MR_FLOAT4 gravityDt;   // xyz gravity, w = dt (slow-mo scaled)
    MR_FLOAT4 wind;        // xyz wind, w unused
    MR_FLOAT4 grid;        // world size x, y, z (m), w = voxel size
    MR_FLOAT4 env;         // x = ground top (m), y = water y (m), z = time, w = unused
    MR_FLOAT4 vortex;      // xyz tornado axis base (m), w = strength (0 = off)
    MR_FLOAT4 vortexShape; // x core radius, y peak tangential speed, z updraft, w height
    MR_UINT   emitterCount;
    MR_UINT   capacity;
    MR_UINT   frameIndex;
    MR_UINT   padding0;
} ParticleSimUniforms;

typedef struct {
    MR_FLOAT4 params; // threshold, knee, intensity, radius
    MR_FLOAT4 texel;  // src xy, dst zw
} BloomUniforms;

typedef struct {
    MR_FLOAT4 params; // exposure, vignette strength, bloom intensity, time
    MR_FLOAT4 grade;  // saturation, contrast (display domain), flash, damage
    MR_FLOAT4 tint;   // rgb, grain
} CompositeUniforms;

typedef struct {
    MR_FLOAT4 position;
    MR_FLOAT4 normal;
} EntityVertex;

#endif /* METRORAZE_SHARED_TYPES_H */
