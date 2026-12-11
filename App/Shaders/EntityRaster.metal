//
//  EntityRaster.metal — rasterized vehicles, debris chunks, C4, laser beam.
//  Drawn in the same render pass as the voxel march with a real depth32Float attachment
//  (depth test lessEqual + write, back-face culling, CCW outward winding — v1-audit P0-R3).
//  Vehicles are built from 0.25 m micro-voxel boxes (shader-lookdev §6); per-part patterns
//  are selected with EntityInstanceGPU.material.w.
//  v3.0: instances >= FrameUniforms.viewmodelStart are the first-person weapon, authored in CAMERA
//  space and projected with viewmodelProj (near 0.02 m, fov 55). The renderer draws them in a second
//  draw call with viewport depth range [0, 0.02], so the weapon never clips into walls.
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
    float4 local = e.model * float4(in.position.xyz, 1.0);
    float3 nl = (e.model * float4(in.normal.xyz, 0.0)).xyz;
    float3 size = float3(length(e.model[0].xyz), length(e.model[1].xyz), length(e.model[2].xyz));
    EntityOut o;
    float4 world = local;
    float3 n = normalize(nl);
    if (iid >= u.viewmodelStart) {
        // camera space -> clip with the viewmodel projection; lighting in world space
        o.position = u.viewmodelProj * local;
        world = u.camToWorld * local;
        n = normalize((u.camToWorld * float4(nl, 0.0)).xyz);
    } else {
        o.position = u.viewProj * world;
    }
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
    texture3d<uint, access::sample> coarse [[texture(MR_TEX_COARSE)]],
    texture3d<uint, access::sample> macro [[texture(MR_TEX_MACRO)]])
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
    } else if (pattern == MR_PAT_REBAR) {
        // ribbed deformed bar: ribs every 0.1 m along the long (local z) axis
        albedo *= 0.8 + 0.35 * step(0.55, fract((lp.z + hs.z) / 0.1));
        jitter = 1.0;
    } else if (pattern == MR_PAT_CONCRETE) {
        float3 fc = floor((lp + hs) / 0.1);
        jitter = 0.86 + 0.24 * mr_hash31(fc + float3(in.emissive.w * 13.0));
        float cr = mr_vnoise(((aN.x > 0.5) ? lp.yz : ((aN.y > 0.5) ? lp.xz : lp.xy)) * 4.0 + in.emissive.w * 5.0);
        albedo *= 1.0 - 0.6 * (1.0 - smoothstep(0.0, 0.03, fabs(cr - 0.5)));
    } else if (pattern == MR_PAT_WOODGRAIN) {
        float g = mr_vnoise(float2((lp.x + lp.z) * 1.5, lp.y * 30.0 + in.emissive.w * 9.0));
        albedo *= 0.8 + 0.35 * g;
    } else if (pattern == MR_PAT_BRICKWORK) {
        float2 b = float2((lp.x + lp.z + hs.x) / 0.2, (lp.y + hs.y) / 0.1);
        b.x += 0.5 * fmod(floor(b.y), 2.0);
        float2 fr = fract(b);
        float mortar = 1.0 - smoothstep(0.04, 0.09, min(min(fr.x, 1.0 - fr.x) * 2.0, min(fr.y, 1.0 - fr.y)));
        albedo = mix(albedo, float3(0.4793, 0.4287, 0.3613), mortar * 0.8);
    }
    albedo *= jitter;

    float3 col;
    bool viewmodel = in.material.x < -0.5;   // flagged by the renderer (metal = -1 => no world shadow)
    if (pattern == MR_PAT_RING) {
        float pulse = 0.55 + 0.45 * sin(time * 9.0 + in.emissive.w);
        float3 c = emis * pulse;
        float t0 = length(in.worldPos - u.cameraPos.xyz);
        o.color = float4(mr_apply_fog(c, rd, t0, u.cameraPos.y, u), 1.0);
        o.linearDepth = in.viewDepth;
        return o;
    }
    if (pattern == MR_PAT_METEOR) {
        float n = mr_vnoise(lp.xy * 3.0 + time * 6.0) * 0.6 + mr_vnoise(lp.yz * 5.0 - time * 4.0) * 0.4;
        float3 hot = mix(float3(1.0, 0.25, 0.02), float3(1.0, 0.85, 0.45), n);
        o.color = float4(hot * (6.0 + 6.0 * n), 1.0);
        o.linearDepth = in.viewDepth;
        return o;
    }
    if (pattern == MR_PAT_FUNNEL) {
        float band = mr_vnoise(float2(atan2(lp.z, lp.x) * 3.0 + time * 4.0, lp.y * 0.08 - time * 0.6));
        float alpha = saturate(in.color.w) * (0.45 + 0.55 * band);
        float dither = fract(sin(dot(in.position.xy, float2(12.9898, 78.233))) * 43758.5453);
        if (dither > alpha) discard_fragment();
        float3 c = mix(float3(0.10, 0.095, 0.09), float3(0.32, 0.29, 0.26), band);
        c *= mr_hemi(N, u) * 1.4 + 0.15;
        float t0 = length(in.worldPos - u.cameraPos.xyz);
        o.color = float4(mr_apply_fog(c, rd, t0, u.cameraPos.y, u), 1.0);
        o.linearDepth = in.viewDepth;
        return o;
    }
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
        if (!viewmodel && (u.flags & MR_FLAG_SOFT_SHADOW) != 0u && dot(N, L) > 0.0) {
            RayHit s = mr_trace_voxels(in.worldPos + N * (0.05 * mr_voxel_size(u)), L, u.shadowParams.x * 0.5,
                                       max(u.shadowSamples / 2u, 16u), voxels, coarse, macro, u, false);
            shadow = s.hit ? 0.0 : 1.0;
        }
        float ndl = saturate(dot(N, L));
        float3 sun = u.sunColor.xyz * u.sunDir.w;
        float groundAO = viewmodel ? 1.0 : mix(0.55, 1.0, saturate((in.worldPos.y - u.gridInfo.x) / 2.0 + 0.5 * N.y + 0.5));
        col = albedo * (sun * ndl * shadow + mr_hemi(N, u) * groundAO);
        float metallic = viewmodel ? (-in.material.x - 1.0) : in.material.x;
        float rough = max(in.material.y, 0.04);
        float3 H = normalize(L + V);
        float3 F0 = mix(float3(0.04), albedo, metallic);
        float spec = pow(saturate(dot(N, H)), mix(16.0, 160.0, 1.0 - rough)) * ndl * shadow;
        col += F0 * spec * sun * 0.4;
        float3 r = reflect(rd, N);
        float F = mr_schlick(dot(N, V), 0.04);
        col += mr_sky_color(r, u) * F * in.material.z * 0.5;
        if (pattern == MR_PAT_GLASSY) {
            float Fg = mr_schlick(dot(N, V), 0.06);
            col = mix(float3(0.006, 0.012, 0.02), mr_sky_color(r, u) * 0.9, Fg) + albedo * 0.05;
        }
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
    if (!viewmodel) col = mr_apply_fog(col, rd, t, u.cameraPos.y, u);
    o.color = float4(col, 1.0);
    o.linearDepth = in.viewDepth;
    return o;
}
