//
//  EntityRaster.metal — rasterized vehicles, debris chunks, C4, laser beam.
//  Drawn in the same render pass as the voxel march with a real depth32Float attachment
//  (depth test lessEqual + write, back-face culling, CCW outward winding — v1-audit P0-R3).
//  Vehicles are built from 0.25 m micro-voxel boxes (shader-lookdev §6); per-part patterns
//  are selected with EntityInstanceGPU.material.w.
//
#include <metal_stdlib>
#include "SharedTypes.h"
#include "Common.metal.h"
using namespace metal;

struct EntityIn {
    float4 position [[attribute(0)]];
    float4 normal   [[attribute(1)]];
};

struct EntityOut {
    float4 position [[position]];
    float3 worldPos;
    float3 normal;
    float3 localPos;   // meters inside the box, origin at the box centre
    float3 boxSize;    // meters
    float4 color;
    float4 material;
    float4 emissive;
    float viewDepth;
};

vertex EntityOut entity_vs(
    EntityIn in [[stage_in]],
    constant FrameUniforms &u [[buffer(MR_BUF_FRAME)]],
    const device EntityInstanceGPU *entities [[buffer(MR_BUF_ENTITIES)]],
    uint iid [[instance_id]])
{
    EntityInstanceGPU e = entities[iid];
    float4 world = e.model * float4(in.position.xyz, 1.0);
    float3 n = normalize((e.model * float4(in.normal.xyz, 0.0)).xyz);
    float3 size = float3(length(e.model[0].xyz), length(e.model[1].xyz), length(e.model[2].xyz));
    EntityOut o;
    o.position = u.viewProj * world;
    o.worldPos = world.xyz;
    o.normal = n;
    o.localPos = in.position.xyz * size;
    o.boxSize = size;
    o.color = e.color;
    o.material = e.material;
    o.emissive = e.emissive;
    o.viewDepth = dot(world.xyz - u.cameraPos.xyz, u.camForward.xyz);
    return o;
}

struct EntityFSOut {
    float4 color [[color(0)]];
    float linearDepth [[color(1)]];
};

inline float mr_camo(float3 p) {
    // 3-tone splinter: cellular-ish value noise thresholds 0.33 / 0.66
    float n = mr_vnoise(p.xz * 0.6 + p.y * 0.3) * 0.7 + mr_vnoise(p.zy * 1.3) * 0.3;
    return n;
}

fragment EntityFSOut entity_fs(
    EntityOut in [[stage_in]],
    constant FrameUniforms &u [[buffer(MR_BUF_FRAME)]],
    texture3d<uint, access::sample> voxels [[texture(MR_TEX_VOXELS)]],
    texture3d<uint, access::sample> coarse [[texture(MR_TEX_COARSE)]])
{
    EntityFSOut o;
    float3 N = normalize(in.normal);
    float3 L = u.sunDir.xyz;
    float3 V = normalize(u.cameraPos.xyz - in.worldPos);
    float3 rd = -V;
    int pattern = int(in.material.w + 0.5);
    float3 albedo = in.color.xyz;
    float3 emis = in.emissive.xyz;
    float3 lp = in.localPos;
    float3 hs = in.boxSize * 0.5;
    float time = u.cameraPos.w;

    // micro-voxel read: 0.25 m cell value jitter + edge bevel darkening (lookdev §6: bevel 0.02 m)
    float3 cellId = floor((lp + hs) / 0.25);
    float jitter = 0.94 + 0.12 * mr_hash31(cellId + float3(float(pattern) * 3.1));
    float3 dEdge = hs - fabs(lp);
    float3 aN = fabs(N);
    float2 de = (aN.x > 0.5) ? dEdge.yz : ((aN.y > 0.5) ? dEdge.xz : dEdge.xy);
    float edge = 1.0 - smoothstep(0.0, 0.05, min(de.x, de.y));

    if (pattern == MR_PAT_ERA) {
        float2 t = floor((lp.xz + hs.xz) / 0.75);
        albedo *= 0.92 + 0.16 * mr_hash21(t + floor(lp.y));
    } else if (pattern == MR_PAT_TRACK) {
        albedo *= 0.85 + 0.30 * step(0.5, fract((lp.z + hs.z + in.emissive.w) / 0.5));   // w = track phase (m)
    } else if (pattern == MR_PAT_STRIPES) {
        float s = step(fract((lp.x + lp.y + lp.z) / 0.5), 0.5);
        albedo = mix(float3(0.0056), float3(1.0, 0.4342, 0.0), s);
    } else if (pattern == MR_PAT_CAMO) {
        float c = mr_camo(lp * 1.3 + float3(in.emissive.w * 7.0));   // local space: camo stays on the hull
        float3 c0 = float3(0.1500, 0.1812, 0.2159);
        float3 c1 = float3(0.1070, 0.1329, 0.1620);
        float3 c2 = float3(0.0782, 0.0976, 0.1221);
        albedo = c < 0.40 ? c0 : (c < 0.62 ? c1 : c2);
        float panel = max(step(fract(lp.z + hs.z), 0.04), step(fract(lp.x + hs.x), 0.03));
        albedo *= 1.0 - 0.1 * panel;
    } else if (pattern == MR_PAT_WHEEL) {
        float r = length(lp.yz) / max(min(hs.y, hs.z), 1e-3);
        albedo *= (r > 0.72 && r < 0.9) ? 1.25 : 1.0;
    } else if (pattern == MR_PAT_SLEEVE) {
        albedo *= (fract((lp.z + hs.z) / 1.0) < 0.25) ? 0.92 : 1.0;
    } else if (pattern == MR_PAT_DEBRIS) {
        jitter = 0.85 + 0.3 * mr_hash31(cellId * 0.5 + float3(in.emissive.w));
    }
    albedo *= jitter;

    float3 col;
    if (pattern == MR_PAT_BEAM || pattern == MR_PAT_FLAME || pattern == MR_PAT_LENS || pattern == MR_PAT_NAVLIGHT) {
        float k = 1.0;
        if (pattern == MR_PAT_FLAME) {
            // afterburner: core blue-white -> orange -> tail, Mach diamonds (lookdev §6.2)
            float s = saturate((hs.z - lp.z) / max(in.boxSize.z, 1e-3));
            float3 core = float3(0.5210, 0.6867, 1.0);
            float3 mid = float3(1.0, 0.2542, 0.0232);
            float3 tail = float3(0.1946, 0.0130, 0.0024);
            float3 c = (s < 0.35) ? mix(core, mid, s / 0.35) : mix(mid, tail, (s - 0.35) / 0.65);
            float diamonds = 0.75 + 0.25 * sin(s * 18.0 - time * 12.0);
            float thr = in.emissive.w;
            col = c * mix(7.0, 2.0, s) * diamonds * mix(0.6, 1.0, thr);
            float r = length(lp.xy / max(hs.xy, float2(1e-3)));
            col *= saturate(1.2 - r * 0.6);
        } else if (pattern == MR_PAT_NAVLIGHT) {
            k = smoothstep(0.9, 1.0, sin((time + in.emissive.w) * 6.2831853)) + 0.3;
            col = emis * k;
        } else if (pattern == MR_PAT_BEAM) {
            float r = length(lp.xy / max(hs.xy, float2(1e-3)));
            col = emis * (1.4 - r) * (0.85 + 0.15 * sin(lp.z * 3.0 - time * 40.0));
        } else {
            col = emis;
        }
    } else {
        float shadow = 1.0;
        if ((u.flags & MR_FLAG_SOFT_SHADOW) != 0u && dot(N, L) > 0.0) {
            RayHit s = mr_trace_voxels(in.worldPos + N * 0.05, L, u.shadowParams.x * 0.5,
                                       max(u.shadowSamples / 2u, 16u), voxels, coarse, false);
            shadow = s.hit ? 0.0 : 1.0;
        }
        float ndl = saturate(dot(N, L));
        float3 sun = u.sunColor.xyz * u.sunDir.w;
        float groundAO = mix(0.55, 1.0, saturate((in.worldPos.y - 5.0) / 2.0 + 0.5 * N.y + 0.5));
        col = albedo * (sun * ndl * shadow + mr_hemi(N, u) * groundAO);
        float metallic = in.material.x;
        float rough = max(in.material.y, 0.04);
        float3 H = normalize(L + V);
        float3 F0 = mix(float3(0.04), albedo, metallic);
        float spec = pow(saturate(dot(N, H)), mix(16.0, 160.0, 1.0 - rough)) * ndl * shadow;
        col += F0 * spec * sun * 0.4;
        float3 r = reflect(rd, N);
        float F = mr_schlick(dot(N, V), 0.04);
        col += mr_sky_color(r, u) * F * in.material.z * 0.5;
        if (pattern == MR_PAT_CANOPY) {
            // gold-amber coated canopy (lookdev §6.2)
            float3 coat = float3(0.6939, 0.3712, 0.0529);
            float Fc = 0.18 + 0.82 * pow(1.0 - saturate(dot(N, V)), 5.0);
            float3 refl = mr_sky_color(r, u) * coat * 1.25;
            float3 sunSpec = sun * pow(saturate(dot(r, L)), 220.0) * shadow;
            col = mix(float3(0.0232, 0.0130, 0.0030), refl, Fc) + sunSpec * coat;
        }
        // bevel highlight / micro-voxel edge read
        col *= 1.0 - 0.18 * edge;
        col += sun * 0.02 * edge * ndl * shadow;
        col += emis;
    }
    float t = length(in.worldPos - u.cameraPos.xyz);
    col = mr_apply_fog(col, rd, t, u.cameraPos.y, u);
    o.color = float4(col, 1.0);
    o.linearDepth = in.viewDepth;
    return o;
}
