//
//  SharedTypes.h — MetroRaze CPU/GPU shared layout (16-byte aligned, no float3).
//  Included by Swift via MetroRaze-Bridging-Header.h and by every .metal file.
//  v2.0: Metal-convention depth (NDC z in [0,1]), hemisphere sky light, 4^3 bricks,
//        water mask texture, entity emissive/pattern channel, exposure reduction buffer.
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

#define MR_WORLD_X        512
#define MR_WORLD_Y        128
#define MR_WORLD_Z        512
// Coarse occupancy bricks (4^3). Coarse = 1 when the brick holds any solid voxel ABOVE the
// ground layer (y > MR_GROUND_Y); ground voxels (y <= MR_GROUND_Y) are handled by a plane test.
#define MR_BRICK          4
#define MR_COARSE_X       128
#define MR_COARSE_Y       32
#define MR_COARSE_Z       128
#define MR_GROUND_Y       4      // road / ground voxel layer (top surface at y = 5.0)
#define MR_WATER_Y        4.0f   // analytic water plane (top of the sea-level voxel layer y = 3)
#define MR_MAX_MATERIALS  32
#define MR_MAX_LIGHTS     16
#define MR_MAX_EMITTERS   64
#define MR_PARTICLE_COUNT 32768
#define MR_MAX_ENTITIES   2048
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
// Engine-internal ids (17+): shader-side tint variants requested by architecture-upgrade.json.
#define MR_MAT_WATER         17   // reserved (water is an analytic plane + 2D mask, never a voxel)
#define MR_MAT_BEDROCK       18
#define MR_MAT_PAINT_RED     19   // #9B2D20 cars / awnings / containers
#define MR_MAT_PAINT_BLUE    20   // #2E4A6B
#define MR_MAT_PAINT_YELLOW  21   // #E8A200 cranes / taxis
#define MR_MAT_PAINT_WHITE   22   // #D8D8D2 airliners / cables / vans
#define MR_MAT_PAINT_GREEN   23   // #2F5D4A awnings / scaffold nets
#define MR_MAT_FOLIAGE       24   // street-tree crowns
#define MR_MAT_NEON_CYAN     25   // fountain jets / signage
#define MR_MAT_LAMP_WARM     26   // 2700 K light strips / windows / runway lights
#define MR_MAT_NEON_RED      27   // beacons / nav lights
#define MR_MAT_EARTH         28   // ground fill below the road layer
#define MR_MAT_COUNT         29

#define MR_FLAG_REFLECTIONS  1u
#define MR_FLAG_HARDWARE_RT  2u   // only set when a real HW ray-tracing path is active (never in v2.0)
#define MR_FLAG_AO           4u
#define MR_FLAG_SOFT_SHADOW  8u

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

typedef struct {
    MR_FLOAT4X4 viewProj;
    MR_FLOAT4X4 invViewProj;
    MR_FLOAT4   cameraPos;       // xyz, w = time (s)
    MR_FLOAT4   camForward;      // xyz unit view forward, w = projScale (pixels per unit size at depth 1)
    MR_FLOAT4   sunDir;          // toward sun (normalized), w = intensity
    MR_FLOAT4   sunColor;        // linear rgb, w = penumbra cone (rad)
    MR_FLOAT4   skyZenith;       // linear rgb, w = exposure
    MR_FLOAT4   skyHorizon;      // linear rgb, w = flat ambient (legacy)
    MR_FLOAT4   groundColor;     // hemisphere ground rgb, w = water plane y
    MR_FLOAT4   ambientSky;      // hemisphere sky rgb, w = hemisphere intensity
    MR_FLOAT4   fogParams;       // density, heightFalloff, maxDist, sunScatterBoost
    MR_FLOAT4   resolution;      // w, h, 1/w, 1/h
    MR_FLOAT4   shake;           // x,y unused (shake is applied to the camera on CPU), z = flash, w = dusk 0..1
    MR_FLOAT4   lookParams;      // pixelAngle (rad/px), aoStrength, detailFadeDist, highQuality (1/0)
    MR_FLOAT4   shadowParams;    // shadowMaxDist, bias, contactSamples, bevelMaxDist
    MR_UINT     frameIndex;
    MR_UINT     flags;
    MR_UINT     lightCount;
    MR_UINT     entityCount;
    MR_UINT     shadowSamples;   // sun shadow DDA steps (96 / 48)
    MR_UINT     maxSteps;
    MR_UINT     reflectionSteps;
    MR_UINT     waterReflectSteps;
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
    MR_FLOAT4   color;     // linear albedo rgb, w unused (1)
    MR_FLOAT4   material;  // metal, rough, reflect, pattern id (MR_PAT_*)
    MR_FLOAT4   emissive;  // linear rgb * intensity, w = pattern parameter (throttle, pulse phase, ...)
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
    MR_FLOAT4 gravityDt;
    MR_FLOAT4 wind;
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
