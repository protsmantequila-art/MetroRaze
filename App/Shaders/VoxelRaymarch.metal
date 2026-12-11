//
//  VoxelRaymarch.metal — full-screen primary ray march (pass 1 of the scene pass).
//  Outputs: color(0) HDR rgba16Float, color(1) linear view depth r32Float (for soft particles),
//  and hardware depth via [[depth(any)]] so rasterized vehicles/entities are depth-tested
//  against the voxel city (v1-audit P0-R3).
//  v3.0: runtime grid + 16^3 macro texture; demolition scene adds an analytic field plane outside
//  the 10 cm grid; the water plane is only active in the city (gridInfo.y > -100).
//
#include <metal_stdlib>
#include "SharedTypes.h"
#include "Common.metal.h"
using namespace metal;

struct FullscreenOut {
    float4 position [[position]];
    float2 uv;
};

vertex FullscreenOut voxel_vs(uint vid [[vertex_id]]) {
    float2 pos = float2(float((vid << 1) & 2u), float(vid & 2u));
    FullscreenOut o;
    o.position = float4(pos * 2.0 - 1.0, 0.0, 1.0);
    o.uv = float2(pos.x, 1.0 - pos.y);
    return o;
}

struct VoxelFragOut {
    float4 color [[color(0)]];
    float linearDepth [[color(1)]];
    float depth [[depth(any)]];
};

inline float mr_ndc_depth(float3 worldPos, constant FrameUniforms &u) {
    float4 clip = u.viewProj * float4(worldPos, 1.0);
    return saturate(clip.z / max(clip.w, 1e-5));
}

fragment VoxelFragOut voxel_fs(
    FullscreenOut in [[stage_in]],
    constant FrameUniforms &u [[buffer(MR_BUF_FRAME)]],
    constant MaterialGPU *materials [[buffer(MR_BUF_MATERIALS)]],
    constant PointLightGPU *lights [[buffer(MR_BUF_LIGHTS)]],
    texture3d<uint, access::sample> voxels [[texture(MR_TEX_VOXELS)]],
    texture3d<uint, access::sample> coarse [[texture(MR_TEX_COARSE)]],
    texture2d<float, access::sample> waterTex [[texture(MR_TEX_WATER)]],
    texture3d<uint, access::sample> macro [[texture(MR_TEX_MACRO)]])
{
    VoxelFragOut out;
    float2 uv = in.uv;
    float2 ndc = float2(uv.x * 2.0 - 1.0, (1.0 - uv.y) * 2.0 - 1.0);
    float4 nearH = u.invViewProj * float4(ndc, 0.0, 1.0);
    float4 farH  = u.invViewProj * float4(ndc, 1.0, 1.0);
    float3 nearW = nearH.xyz / nearH.w;
    float3 farW  = farH.xyz / farH.w;
    float3 origin = u.cameraPos.xyz;
    float3 dir = normalize(farW - nearW);
    float maxDist = u.fogParams.z;
    float camFwdDot = max(dot(dir, u.camForward.xyz), 1e-3);

    // Analytic water plane (river / pond / bay) caps the march where the mask says "water".
    float waterY = u.gridInfo.y;
    float tWater = -1.0;
    float waterMask = 0.0;
    if (waterY > -100.0 && dir.y < -1e-4 && origin.y > waterY) {
        float tw = (waterY - origin.y) / dir.y;
        if (tw < maxDist) {
            float3 pw = origin + dir * tw;
            waterMask = mr_water_mask(waterTex, pw.xz, u);
            if (waterMask > 0.0) tWater = tw;
        }
    }
    float traceDist = tWater > 0.0 ? tWater : maxDist;

    // Primary rays ignore a solid voxel the camera itself sits in (P0-G2: no single-colour screen).
    RayHit hit = mr_trace_voxels(origin, dir, traceDist, max(u.maxSteps, 1u), voxels, coarse, macro, u, true);

    if (hit.hit) {
        float3 col = mr_shade_hit(hit, dir, origin, u, materials, lights, voxels, coarse, macro);
        out.color = float4(col, 1.0);
        out.linearDepth = hit.t * camFwdDot;
        out.depth = mr_ndc_depth(hit.pos, u);
        return out;
    }

    if (tWater > 0.0) {
        float3 col = mr_shade_water(origin, dir, tWater, waterMask, u, materials, voxels, coarse, macro);
        col = mr_apply_fog(col, dir, tWater, origin.y, u);
        float3 pw = origin + dir * tWater;
        out.color = float4(col, 1.0);
        out.linearDepth = tWater * camFwdDot;
        out.depth = mr_ndc_depth(pw, u);
        return out;
    }

    // Demolition field: analytic ground plane outside the 10 cm grid (lit, shadowed by the grid).
    if (mr_is_demo(u) && dir.y < -1e-4 && origin.y > u.gridInfo.x) {
        float tg = (u.gridInfo.x - origin.y) / dir.y;
        if (tg > 0.0 && tg < maxDist) {
            float3 pg = origin + dir * tg;
            RayHit gh;
            gh.hit = true; gh.t = tg; gh.pos = pg; gh.gpos = pg / mr_voxel_size(u);
            gh.normal = float3(0.0, 1.0, 0.0); gh.material = uint(MR_MAT_GRASS); gh.crack = 0u;
            gh.cell = int3(floor(gh.gpos)); gh.steps = 0u;
            float sh = 1.0;
            if ((u.flags & MR_FLAG_SOFT_SHADOW) != 0u) sh = mr_sun_shadow(gh, u, voxels, coarse, macro);
            float3 alb = mr_shade_field(pg, tg, u);
            float3 c = alb * (u.sunColor.xyz * u.sunDir.w * saturate(u.sunDir.y) * sh + mr_hemi(gh.normal, u));
            c = mr_apply_fog(c, dir, tg, origin.y, u);
            out.color = float4(c, 1.0);
            out.linearDepth = tg * camFwdDot;
            out.depth = mr_ndc_depth(pg, u);
            return out;
        }
    }

    // Step budget exhausted inside the scene: output fog, never raw sky (P1-S6).
    float3 col;
    if (hit.t < traceDist - 1.0 && hit.steps + 1u >= u.maxSteps) {
        col = mr_apply_fog(float3(0.0), dir, maxDist, origin.y, u);
    } else {
        col = mr_sky_color(dir, u);
        col = mix(col, mr_apply_fog(col, dir, maxDist, origin.y, u), 0.25 * (1.0 - saturate(dir.y * 4.0)));
    }
    out.color = float4(col, 1.0);
    out.linearDepth = maxDist;
    out.depth = 1.0;
    return out;
}
