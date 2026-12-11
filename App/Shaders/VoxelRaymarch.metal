#include <metal_stdlib>
#include "SharedTypes.h"
#include "Common.metal.h"
using namespace metal;

struct FullscreenOut {
    float4 position [[position]];
    float2 uv;
};

vertex FullscreenOut voxel_vs(uint vid [[vertex_id]]) {
    // Fullscreen triangle
    float2 pos = float2((vid << 1) & 2, vid & 2);
    FullscreenOut o;
    o.position = float4(pos * 2.0 - 1.0, 0.0, 1.0);
    o.uv = float2(pos.x, 1.0 - pos.y);
    return o;
}

struct VoxelFragOut {
    float4 color [[color(0)]];
    float depth [[color(1)]];
};

fragment VoxelFragOut voxel_fs(
    FullscreenOut in [[stage_in]],
    constant FrameUniforms &u [[buffer(MR_BUF_FRAME)]],
    constant MaterialGPU *materials [[buffer(MR_BUF_MATERIALS)]],
    constant PointLightGPU *lights [[buffer(MR_BUF_LIGHTS)]],
    texture3d<uint, access::sample> voxels [[texture(MR_TEX_VOXELS)]],
    texture3d<uint, access::sample> coarse [[texture(MR_TEX_COARSE)]])
{
    VoxelFragOut out;
    float2 uv = in.uv + u.shake.xy * u.resolution.zw;
    float2 ndc = float2(uv.x * 2.0 - 1.0, (1.0 - uv.y) * 2.0 - 1.0);
    float4 nearH = u.invViewProj * float4(ndc, 0.0, 1.0);
    float4 farH  = u.invViewProj * float4(ndc, 1.0, 1.0);
    float3 nearW = nearH.xyz / max(nearH.w, 1e-5);
    float3 farW  = farH.xyz / max(farH.w, 1e-5);
    float3 origin = u.cameraPos.xyz;
    float3 dir = normalize(farW - nearW);

    // Analytic far bay / sky if ray misses the city AABB entirely after max steps.
    RayHit hit = mr_trace_voxels(origin, dir, u.fogParams.z, max(u.maxSteps, 1u), voxels, coarse);

    // Infinite sea plane at sea level for misses / under-horizon.
    float seaY = u.groundColor.w;
    if (!hit.hit) {
        float3 col = mr_sky_color(dir, u);
        float depth = u.fogParams.z;
        if (fabs(dir.y) > 1e-4) {
            float tSea = (seaY - origin.y) / dir.y;
            if (tSea > 0.0 && tSea < depth) {
                float3 p = origin + dir * tSea;
                float wave = sin(p.x * 0.12 + u.cameraPos.w * 1.3) * 0.35 +
                             sin(p.z * 0.19 + u.cameraPos.w * 0.9) * 0.25;
                float3 N = normalize(float3(-wave * 0.05, 1.0, wave * 0.04));
                float3 refl = reflect(dir, N);
                float fres = 0.02 + 0.98 * pow(1.0 - saturate(dot(N, -dir)), 5.0);
                float3 waterAlb = float3(0.05, 0.18, 0.24);
                float3 skyR = mr_sky_color(refl, u);
                col = mix(waterAlb, skyR, fres);
                float sunGlint = pow(saturate(dot(normalize(refl), normalize(u.sunDir.xyz))), 900.0);
                col += u.sunColor.xyz * sunGlint * 2.0;
                float fog = 1.0 - exp(-u.fogParams.x * tSea);
                col = mix(col, u.skyHorizon.xyz, fog * 0.65);
                depth = tSea;
            }
        }
        out.color = float4(col, 1.0);
        out.depth = depth;
        return out;
    }

    float3 col = mr_shade_hit(hit, dir, u, materials, lights, voxels, coarse);
    // Explosion flash overlay
    col += u.sunColor.xyz * u.shake.z * 0.15;
    out.color = float4(col, 1.0);
    out.depth = hit.t;
    return out;
}
