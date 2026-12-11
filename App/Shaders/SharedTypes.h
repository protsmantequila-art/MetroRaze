//
//  SharedTypes.h — MetroRaze CPU/GPU shared layout (16-byte aligned).
//  Included by Swift via MetroRaze-Bridging-Header.h and by every .metal file.
//
#ifndef METRORAZE_SHARED_TYPES_H
#define METRORAZE_SHARED_TYPES_H

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#define MR_FLOAT4   metal::float4
#define MR_FLOAT4X4 metal::float4x4
#define MR_UINT     metal::uint
#define MR_INT      metal::int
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
#define MR_BRICK          8
#define MR_COARSE_X       64
#define MR_COARSE_Y       16
#define MR_COARSE_Z       64
#define MR_MAX_MATERIALS  32
#define MR_MAX_LIGHTS     16
#define MR_MAX_EMITTERS   64
#define MR_PARTICLE_COUNT 32768
#define MR_MAX_ENTITIES   2048
#define MR_BLOOM_LEVELS   5

// Material IDs — must match /workspace/metro-raze-art/palette.json (ids 1..16).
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
#define MR_MAT_WATER         17   // engine-internal analytic water fill
#define MR_MAT_BEDROCK       18
#define MR_MAT_COUNT         19

#define MR_FLAG_REFLECTIONS  1u
#define MR_FLAG_HARDWARE_RT  2u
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

#define MR_TEX_VOXELS     0
#define MR_TEX_COARSE     1
#define MR_TEX_COLOR      2
#define MR_TEX_DEPTH      3

typedef struct {
    MR_FLOAT4X4 viewProj;
    MR_FLOAT4X4 invViewProj;
    MR_FLOAT4   cameraPos;       // xyz, w = time
    MR_FLOAT4   sunDir;          // toward sun, w = intensity
    MR_FLOAT4   sunColor;        // rgb, w = soft-shadow cone rad
    MR_FLOAT4   skyZenith;       // rgb, w = exposure
    MR_FLOAT4   skyHorizon;      // rgb, w = ambient
    MR_FLOAT4   groundColor;     // rgb, w = sea level y
    MR_FLOAT4   fogParams;       // density, heightFalloff, maxDist, wave
    MR_FLOAT4   resolution;      // w, h, 1/w, 1/h
    MR_FLOAT4   shake;           // xy jitter, z flash, w unused
    MR_UINT     frameIndex;
    MR_UINT     flags;
    MR_UINT     lightCount;
    MR_UINT     entityCount;
    MR_UINT     shadowSamples;
    MR_UINT     maxSteps;
    MR_UINT     reflectionSteps;
    MR_UINT     padding0;
} FrameUniforms;

typedef struct {
    MR_FLOAT4 albedo;    // rgb, w roughness
    MR_FLOAT4 props;     // metal, reflectivity, emissiveStrength, colorJitter
    MR_FLOAT4 emissive;  // rgb, w hardness/hp scale
} MaterialGPU;

typedef struct {
    MR_FLOAT4 positionRadius;
    MR_FLOAT4 colorIntensity;
} PointLightGPU;

typedef struct {
    MR_FLOAT4X4 model;
    MR_FLOAT4   color;
    MR_FLOAT4   material; // metal, rough, reflect, unused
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
    MR_FLOAT4 params; // exposure, vignette, bloom, time
    MR_FLOAT4 grade;  // sat, contrast, flash, damage
    MR_FLOAT4 tint;   // rgb, grain
} CompositeUniforms;

typedef struct {
    MR_FLOAT4 position;
    MR_FLOAT4 normal;
} EntityVertex;

#endif /* METRORAZE_SHARED_TYPES_H */
