#ifndef METRORAZE_COMMON_METAL_H
#define METRORAZE_COMMON_METAL_H
#include <metal_stdlib>
#include "SharedTypes.h"
using namespace metal;

inline float3 mr_hex_to_linear_approx(float3 srgb) {
    // Already expect linear from CPU upload; keep helper for future.
    return srgb;
}

inline float3 mr_sky_color(float3 dir, constant FrameUniforms &u) {
    float elev = saturate(dir.y);
    float3 zenith = u.skyZenith.xyz;
    float3 horizon = u.skyHorizon.xyz;
    float3 mid = mix(horizon, float3(0.25, 0.45, 0.71), 0.45);
    float3 col = mix(horizon, mid, smoothstep(0.0, 0.35, elev));
    col = mix(col, zenith, smoothstep(0.35, 1.0, elev));
    // Sun halo
    float sunDot = saturate(dot(normalize(dir), normalize(u.sunDir.xyz)));
    float halo = pow(sunDot, 48.0) * 1.6 + pow(sunDot, 8.0) * 0.35;
    col += u.sunColor.xyz * halo * 0.55;
    return col;
}

inline float mr_hash11(uint n) {
    n = (n << 13u) ^ n;
    n = n * (n * n * 15731u + 789221u) + 1376312589u;
    return float(n & 0x00ffffffu) / float(0x01000000);
}

inline float3 mr_hash33(uint3 p) {
    uint n = p.x * 73856093u ^ p.y * 19349663u ^ p.z * 83492791u;
    return float3(mr_hash11(n), mr_hash11(n + 17u), mr_hash11(n + 101u));
}

struct RayHit {
    bool hit;
    float t;
    float3 pos;
    float3 normal;
    uint material;
    uint3 cell;
};

inline bool mr_inside_world(int3 c) {
    return c.x >= 0 && c.y >= 0 && c.z >= 0 &&
           c.x < MR_WORLD_X && c.y < MR_WORLD_Y && c.z < MR_WORLD_Z;
}

inline uint mr_sample_voxel(texture3d<uint, access::sample> voxels, int3 c) {
    if (!mr_inside_world(c)) return MR_MAT_AIR;
    return voxels.read(uint3(c)).r;
}

inline uint mr_sample_coarse(texture3d<uint, access::sample> coarse, int3 brick) {
    if (brick.x < 0 || brick.y < 0 || brick.z < 0 ||
        brick.x >= MR_COARSE_X || brick.y >= MR_COARSE_Y || brick.z >= MR_COARSE_Z) {
        return 0u;
    }
    return coarse.read(uint3(brick)).r;
}

// Two-level 3D DDA: coarse 8^3 bricks then fine voxels.
inline RayHit mr_trace_voxels(
    float3 origin,
    float3 dir,
    float maxDist,
    uint maxSteps,
    texture3d<uint, access::sample> voxels,
    texture3d<uint, access::sample> coarse)
{
    RayHit outHit;
    outHit.hit = false;
    outHit.t = maxDist;
    outHit.pos = origin;
    outHit.normal = float3(0, 1, 0);
    outHit.material = MR_MAT_AIR;
    outHit.cell = uint3(0);

    float3 rd = dir;
    // Avoid exact zero components for DDA.
    rd += float3(rd.x == 0.0 ? 1e-8 : 0.0,
                 rd.y == 0.0 ? 1e-8 : 0.0,
                 rd.z == 0.0 ? 1e-8 : 0.0);
    float3 inv = 1.0 / rd;
    float3 ro = origin;

    int3 cell = int3(floor(ro));
    int3 step = int3(rd.x > 0.0 ? 1 : -1, rd.y > 0.0 ? 1 : -1, rd.z > 0.0 ? 1 : -1);
    float3 tDelta = abs(inv);
    float3 tMax;
    tMax.x = ((rd.x > 0.0 ? float(cell.x) + 1.0 : float(cell.x)) - ro.x) * inv.x;
    tMax.y = ((rd.y > 0.0 ? float(cell.y) + 1.0 : float(cell.y)) - ro.y) * inv.y;
    tMax.z = ((rd.z > 0.0 ? float(cell.z) + 1.0 : float(cell.z)) - ro.z) * inv.z;

    float t = 0.0;
    float3 normal = float3(0, 1, 0);
    uint steps = 0;

    while (t < maxDist && steps < maxSteps) {
        steps += 1;
        if (!mr_inside_world(cell)) {
            // Advance into world AABB if starting outside.
            if (cell.x < -8 || cell.y < -8 || cell.z < -8 ||
                cell.x > MR_WORLD_X + 8 || cell.y > MR_WORLD_Y + 8 || cell.z > MR_WORLD_Z + 8) {
                break;
            }
        } else {
            int3 brick = cell / MR_BRICK;
            uint occ = mr_sample_coarse(coarse, brick);
            if (occ == 0u) {
                // Jump to end of this coarse brick along the ray.
                int3 brickMin = brick * MR_BRICK;
                int3 brickMax = brickMin + MR_BRICK;
                float3 exitT;
                exitT.x = ((rd.x > 0.0 ? float(brickMax.x) : float(brickMin.x)) - ro.x) * inv.x;
                exitT.y = ((rd.y > 0.0 ? float(brickMax.y) : float(brickMin.y)) - ro.y) * inv.y;
                exitT.z = ((rd.z > 0.0 ? float(brickMax.z) : float(brickMin.z)) - ro.z) * inv.z;
                float jumpT = min(exitT.x, min(exitT.y, exitT.z)) + 1e-3;
                if (jumpT <= t) jumpT = t + min(tDelta.x, min(tDelta.y, tDelta.z));
                // Re-init DDA cell at jumped position.
                t = jumpT;
                float3 p = ro + rd * t;
                cell = int3(floor(p));
                tMax.x = ((rd.x > 0.0 ? float(cell.x) + 1.0 : float(cell.x)) - ro.x) * inv.x;
                tMax.y = ((rd.y > 0.0 ? float(cell.y) + 1.0 : float(cell.y)) - ro.y) * inv.y;
                tMax.z = ((rd.z > 0.0 ? float(cell.z) + 1.0 : float(cell.z)) - ro.z) * inv.z;
                continue;
            }

            uint mat = mr_sample_voxel(voxels, cell);
            if (mat != MR_MAT_AIR) {
                outHit.hit = true;
                outHit.t = t;
                outHit.pos = ro + rd * t;
                outHit.normal = normal;
                outHit.material = mat;
                outHit.cell = uint3(cell);
                return outHit;
            }
        }

        if (tMax.x < tMax.y) {
            if (tMax.x < tMax.z) {
                cell.x += step.x;
                t = tMax.x;
                tMax.x += tDelta.x;
                normal = float3(-float(step.x), 0.0, 0.0);
            } else {
                cell.z += step.z;
                t = tMax.z;
                tMax.z += tDelta.z;
                normal = float3(0.0, 0.0, -float(step.z));
            }
        } else {
            if (tMax.y < tMax.z) {
                cell.y += step.y;
                t = tMax.y;
                tMax.y += tDelta.y;
                normal = float3(0.0, -float(step.y), 0.0);
            } else {
                cell.z += step.z;
                t = tMax.z;
                tMax.z += tDelta.z;
                normal = float3(0.0, 0.0, -float(step.z));
            }
        }
    }
    return outHit;
}

inline float mr_soft_shadow(
    float3 origin,
    float3 sunDir,
    float maxDist,
    uint samples,
    texture3d<uint, access::sample> voxels,
    texture3d<uint, access::sample> coarse)
{
    float shadow = 1.0;
    float t = 0.15;
    for (uint i = 0; i < samples; ++i) {
        float3 p = origin + sunDir * t;
        int3 c = int3(floor(p));
        if (!mr_inside_world(c)) break;
        int3 brick = c / MR_BRICK;
        if (mr_sample_coarse(coarse, brick) != 0u) {
            if (mr_sample_voxel(voxels, c) != MR_MAT_AIR) {
                shadow = 0.0;
                break;
            }
            shadow *= 0.85;
        }
        t += mix(0.35, 2.5, float(i) / float(max(samples, 1u)));
        if (t > maxDist) break;
    }
    return shadow;
}

inline float mr_voxel_ao(
    int3 cell,
    float3 normal,
    texture3d<uint, access::sample> voxels)
{
    float occ = 0.0;
    float wsum = 0.0;
    int3 n = int3(sign(normal));
    for (int a = -1; a <= 1; ++a) {
        for (int b = -1; b <= 1; ++b) {
            int3 o = cell;
            if (abs(n.x) > 0) { o.y += a; o.z += b; o.x += n.x; }
            else if (abs(n.y) > 0) { o.x += a; o.z += b; o.y += n.y; }
            else { o.x += a; o.y += b; o.z += n.z; }
            float w = (a == 0 && b == 0) ? 1.0 : 0.5;
            wsum += w;
            if (mr_sample_voxel(voxels, o) != MR_MAT_AIR) occ += w;
        }
    }
    return 1.0 - 0.65 * (occ / max(wsum, 1e-3));
}

inline float3 mr_shade_hit(
    RayHit hit,
    float3 viewDir,
    constant FrameUniforms &u,
    constant MaterialGPU *materials,
    constant PointLightGPU *lights,
    texture3d<uint, access::sample> voxels,
    texture3d<uint, access::sample> coarse)
{
    uint mid = min(hit.material, uint(MR_MAX_MATERIALS - 1));
    MaterialGPU mat = materials[mid];
    float3 albedo = mat.albedo.xyz;
    float jitter = mat.props.w;
    if (jitter > 0.0) {
        float3 h = mr_hash33(hit.cell);
        albedo *= (1.0 - jitter) + jitter * h;
    }
    float3 N = normalize(hit.normal);
    float3 L = normalize(u.sunDir.xyz);
    float NdotL = saturate(dot(N, L));
    float shadow = 1.0;
    if ((u.flags & MR_FLAG_SOFT_SHADOW) != 0u) {
        shadow = mr_soft_shadow(hit.pos + N * 0.05, L, 280.0, max(u.shadowSamples, 1u), voxels, coarse);
    }
    float ao = 1.0;
    if ((u.flags & MR_FLAG_AO) != 0u) {
        ao = mr_voxel_ao(int3(hit.cell), N, voxels);
    }
    float3 ambient = u.skyHorizon.xyz * u.skyHorizon.w * ao;
    float3 diffuse = albedo * u.sunColor.xyz * u.sunDir.w * NdotL * shadow;
    float3 color = ambient * albedo + diffuse;

    // Emissive
    color += mat.emissive.xyz * mat.props.z;

    // Point lights (explosions / muzzle)
    uint lc = min(u.lightCount, uint(MR_MAX_LIGHTS));
    for (uint i = 0; i < lc; ++i) {
        float3 toL = lights[i].positionRadius.xyz - hit.pos;
        float dist = length(toL);
        float radius = max(lights[i].positionRadius.w, 0.01);
        float atten = saturate(1.0 - dist / radius);
        atten *= atten;
        float3 ldir = toL / max(dist, 1e-3);
        color += albedo * lights[i].colorIntensity.xyz * lights[i].colorIntensity.w * atten * saturate(dot(N, ldir));
    }

    // Cheap specular for metals / glass
    float metallic = mat.props.x;
    float roughness = max(mat.albedo.w, 0.04);
    float3 H = normalize(L + (-viewDir));
    float spec = pow(saturate(dot(N, H)), mix(8.0, 128.0, 1.0 - roughness));
    color += mix(float3(0.04), albedo, metallic) * spec * shadow * u.sunColor.xyz * 0.6;

    // Water special
    if (hit.material == MR_MAT_WATER) {
        float fres = pow(1.0 - saturate(dot(N, -viewDir)), 5.0);
        float3 reflDir = reflect(viewDir, N);
        float3 sky = mr_sky_color(reflDir, u);
        color = mix(albedo * 0.35 + diffuse * 0.25, sky, 0.35 + 0.5 * fres);
    }

    // Secondary reflection ray (glass / metal / water)
    float reflectivity = mat.props.y;
    if ((u.flags & MR_FLAG_REFLECTIONS) != 0u && reflectivity > 0.08 && u.reflectionSteps > 0u) {
        float fres = reflectivity + (1.0 - reflectivity) * pow(1.0 - saturate(dot(N, -viewDir)), 5.0);
        float3 rdir = reflect(viewDir, N);
        RayHit rh = mr_trace_voxels(hit.pos + N * 0.08, rdir, 180.0, u.reflectionSteps, voxels, coarse);
        float3 rcol;
        if (rh.hit) {
            uint rmid = min(rh.material, uint(MR_MAX_MATERIALS - 1));
            rcol = materials[rmid].albedo.xyz * 0.65;
            rcol += materials[rmid].emissive.xyz * materials[rmid].props.z;
        } else {
            rcol = mr_sky_color(rdir, u);
        }
        color = mix(color, rcol, saturate(fres));
    }

    // Fog
    float fogT = saturate(hit.t / max(u.fogParams.z, 1.0));
    float fog = 1.0 - exp(-u.fogParams.x * hit.t * (1.0 + u.fogParams.y * max(0.0, 40.0 - hit.pos.y)));
    float3 fogCol = mix(u.skyHorizon.xyz, u.skyZenith.xyz, 0.25);
    color = mix(color, fogCol, saturate(fog) * fogT);
    return color;
}

#endif
