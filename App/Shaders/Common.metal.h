//
//  Common.metal.h — MetroRaze v2.0 shared ray-march + look-dev library.
//  Only inline functions and #defines (no program-scope variables), so it can be
//  included by several .metal translation units.
//
//  Spec sources: /workspace/metro-raze-art/shader-lookdev.md (§1-§8),
//                /workspace/metro-raze-review/v1-audit.md (P0-R1, P0-R2, P1-L1..L3, P2-R2/R3).
//
#ifndef METRORAZE_COMMON_METAL_H
#define METRORAZE_COMMON_METAL_H
#include <metal_stdlib>
#include "SharedTypes.h"
using namespace metal;

// ---------------------------------------------------------------------------
// Constants (linear RGB, converted from palette/lookdev sRGB hex)
// ---------------------------------------------------------------------------
#define MR_HALO          float3(1.0000, 0.6939, 0.3813)
#define MR_FOG_COL       float3(0.5841, 0.3968, 0.2705)
#define MR_FOG_TINT      float3(0.8714, 0.3916, 0.1384)
#define MR_GLASS_TINT    float3(0.0762, 0.2122, 0.3231)
#define MR_GLASS_DARK    float3(0.0048, 0.0116, 0.0194)
#define MR_MULLION_COL   float3(0.0232, 0.0296, 0.0369)
#define MR_SPANDREL_COL  float3(0.2131, 0.2198, 0.2265)
#define MR_WARM_2700K    float3(1.000, 0.655, 0.342)
#define MR_WARM_3600K    float3(1.000, 0.773, 0.529)
#define MR_BRICK_COL     float3(0.3278, 0.0685, 0.0423)
#define MR_MORTAR_COL    float3(0.4793, 0.4287, 0.3613)
#define MR_CONCRETE_COL  float3(0.2664, 0.2747, 0.2831)
#define MR_PIER_COL      float3(0.2016, 0.2051, 0.2159)
#define MR_STAIN_COL     float3(0.1119, 0.1144, 0.1221)
#define MR_OFFICE_COL    float3(0.3916, 0.3467, 0.2831)
#define MR_OFFICE_WIN    float3(0.0452, 0.0612, 0.0802)
#define MR_ASPHALT_COL   float3(0.0423, 0.0467, 0.0545)
#define MR_SIDEWALK_COL  float3(0.4851, 0.4678, 0.4179)
#define MR_STRIPE_COL    float3(0.8632, 0.8632, 0.8148)
#define MR_YELLOW_COL    float3(0.8070, 0.5583, 0.0630)
#define MR_WATER_SHALLOW float3(0.0252, 0.1946, 0.2623)
#define MR_WATER_DEEP    float3(0.0044, 0.0423, 0.0844)
#define MR_FOAM_COL      float3(0.8070, 0.9047, 0.8879)
#define MR_SEABED_COL    float3(0.1559, 0.1946, 0.1441)
#define MR_GLASS_F0      0.08
#define MR_GROUND_TOP    5.0

// ---------------------------------------------------------------------------
// §1 Hashes / noise
// ---------------------------------------------------------------------------
inline float mr_hash21(float2 p) {
    float3 q = fract(float3(p.x, p.y, p.x) * 0.1031);
    q += dot(q, q.yzx + 33.33);
    return fract((q.x + q.y) * q.z);
}
inline float mr_hash31(float3 p3) {
    p3 = fract(p3 * 0.1031);
    p3 += dot(p3, p3.zyx + 31.32);
    return fract((p3.x + p3.y) * p3.z);
}
inline float mr_vnoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    float a = mr_hash21(i);
    float b = mr_hash21(i + float2(1.0, 0.0));
    float c = mr_hash21(i + float2(0.0, 1.0));
    float d = mr_hash21(i + float2(1.0, 1.0));
    return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}
inline float2 mr_face_uv(float3 p, float3 n) {
    return float2(fabs(n.x) > 0.5 ? p.z : p.x, p.y - float(MR_GROUND_Y));
}
inline float mr_aa_width(float t, float pixelAngle) { return max(t * pixelAngle, 1e-3); }
inline float mr_line_mask(float d, float w, float aa) {
    return 1.0 - smoothstep(w * 0.5 - aa, w * 0.5 + aa, fabs(d));
}
inline float mr_schlick(float cosT, float F0) {
    return F0 + (1.0 - F0) * pow(1.0 - saturate(cosT), 5.0);
}

// ---------------------------------------------------------------------------
// Sky (6-stop palette ramp + Mie halo + sun disc) and golden-hour fog (§1, §4.4)
// ---------------------------------------------------------------------------
inline float3 mr_sky_ramp(float e) {
    float3 c = float3(0.9131, 0.4621, 0.1946);                               // #F5B57A horizon
    c = mix(c, float3(0.8308, 0.3916, 0.1878), smoothstep(0.00, 0.12, e));   // #EBA878
    c = mix(c, float3(0.7682, 0.3712, 0.1746), smoothstep(0.12, 0.30, e));   // #E3A474
    c = mix(c, float3(0.2747, 0.3663, 0.5520), smoothstep(0.30, 0.55, e));   // #8FA3C4
    c = mix(c, float3(0.0497, 0.1683, 0.4621), smoothstep(0.55, 0.80, e));   // #3F72B5
    c = mix(c, float3(0.0137, 0.0497, 0.1946), smoothstep(0.80, 1.00, e));   // #1F3F7A zenith
    return c;
}
inline float mr_hg_phase(float mu, float g) {
    float g2 = g * g;
    float d = max(1.0 + g2 - 2.0 * g * mu, 1e-4);
    return (1.0 - g2) / (4.0 * M_PI_F * d * sqrt(d));
}
inline float3 mr_sky_color(float3 rd, constant FrameUniforms &u) {
    float e = saturate(asin(clamp(rd.y, -1.0, 1.0)) / (M_PI_F * 0.5));
    float3 c = mr_sky_ramp(e);
    float mu = saturate(dot(rd, u.sunDir.xyz));
    float mie = mr_hg_phase(mu, 0.76) * 0.06;
    c += MR_HALO * (mie * 2.2 + pow(mu, 64.0) * 0.45);
    c += u.sunColor.xyz * u.sunDir.w * smoothstep(0.99985, 0.99995, mu);   // sun disc -> bloom source
    return c;
}
inline float3 mr_apply_fog(float3 col, float3 rd, float t, float y0, constant FrameUniforms &u) {
    float dens = u.fogParams.x;
    float hf = u.fogParams.y;
    float hAtten = exp(-hf * max(y0 - 3.0, 0.0));
    float3 et = float3(1.00, 1.08, 1.25) * dens * t;
    float3 T = exp(-(et * et) * hAtten);
    float mu = saturate(dot(rd, u.sunDir.xyz));
    float hz = saturate(1.0 - fabs(rd.y) * 2.0);
    float3 insc = mix(MR_FOG_COL, MR_FOG_TINT, hz * hz) + MR_HALO * pow(mu, 8.0) * u.fogParams.w;
    T = max(T, float3(0.12));
    return col * T + insc * (1.0 - T);
}
inline float3 mr_hemi(float3 n, constant FrameUniforms &u) {
    // P1-L1: hemisphere sky light (cool blue-grey sky fill + warm ground bounce)
    return mix(u.groundColor.xyz, u.ambientSky.xyz, saturate(n.y * 0.5 + 0.5)) * u.ambientSky.w;
}

// ---------------------------------------------------------------------------
// Voxel access
// ---------------------------------------------------------------------------
inline bool mr_inside_world(int3 c) {
    return c.x >= 0 && c.y >= 0 && c.z >= 0 &&
           c.x < MR_WORLD_X && c.y < MR_WORLD_Y && c.z < MR_WORLD_Z;
}
inline uint mr_mat_at(texture3d<uint, access::sample> voxels, int3 c) {
    if (!mr_inside_world(c)) return uint(MR_MAT_AIR);
    return voxels.read(uint3(c)).r;
}
inline bool mr_solid(texture3d<uint, access::sample> voxels, int3 c) {
    return mr_mat_at(voxels, c) != uint(MR_MAT_AIR);
}
// 2D water mask: 0 = land, > 0 = water (value = shore distance / 64 m). Outside the grid is open bay.
inline float mr_water_mask(texture2d<float, access::sample> waterTex, float2 xz) {
    float2 lo = float2(0.0);
    float2 hi = float2(float(MR_WORLD_X) - 0.5, float(MR_WORLD_Z) - 0.5);
    float2 cl = clamp(xz, lo, hi);
    float m = waterTex.read(uint2(cl)).r;
    float outside = length(xz - cl);
    if (outside > 0.0) {
        float shore = (m > 0.0 ? m * 64.0 : 0.0) + outside;
        return clamp(shore / 64.0, 1.0 / 255.0, 1.0);
    }
    return m;
}

struct RayHit {
    bool hit;
    float t;
    float3 pos;
    float3 normal;
    uint material;
    int3 cell;
    uint steps;
};

inline float3 mr_exit_normal(float3 ex, int3 stepv) {
    if (ex.x <= ex.y && ex.x <= ex.z) return float3(-float(stepv.x), 0.0, 0.0);
    if (ex.y <= ex.z) return float3(0.0, -float(stepv.y), 0.0);
    return float3(0.0, 0.0, -float(stepv.z));
}

// Two-level DDA (coarse 4^3 bricks + fine voxels).
//  * P0-R1: slab-intersect the world AABB first and start at the grid entry, so cameras
//    outside / above the grid (fighter at any altitude) never lose the city.
//  * P0-R2: when an empty brick is skipped, the normal is set from the brick EXIT axis,
//    so the first voxel hit after a skip gets the correct face normal (no 8 m light blocks).
//  * Ground layer (y <= MR_GROUND_Y) is excluded from coarse occupancy; rays that dip below
//    y = 5.0 inside an empty brick are advanced to that plane and stepped finely (P1-S6).
inline RayHit mr_trace_voxels(
    float3 origin,
    float3 dir,
    float maxDist,
    uint maxSteps,
    texture3d<uint, access::sample> voxels,
    texture3d<uint, access::sample> coarse,
    bool skipSolidStart)
{
    RayHit h;
    h.hit = false;
    h.t = maxDist;
    h.pos = origin + dir * maxDist;
    h.normal = float3(0.0, 1.0, 0.0);
    h.material = uint(MR_MAT_AIR);
    h.cell = int3(0);
    h.steps = 0u;

    float3 rd = dir;
    rd.x = fabs(rd.x) < 1e-6 ? 1e-6 : rd.x;
    rd.y = fabs(rd.y) < 1e-6 ? 1e-6 : rd.y;
    rd.z = fabs(rd.z) < 1e-6 ? 1e-6 : rd.z;
    float3 inv = 1.0 / rd;
    float3 worldMax = float3(float(MR_WORLD_X), float(MR_WORLD_Y), float(MR_WORLD_Z));

    // --- slab entry (P0-R1)
    float3 t0 = (float3(0.0) - origin) * inv;
    float3 t1 = (worldMax - origin) * inv;
    float3 tmin3 = min(t0, t1);
    float3 tmax3 = max(t0, t1);
    float tEnter = max(max(tmin3.x, tmin3.y), tmin3.z);
    float tExit = min(min(min(tmax3.x, tmax3.y), tmax3.z), maxDist);
    if (tExit <= max(tEnter, 0.0)) {
        return h;
    }
    int3 stepv = int3(rd.x > 0.0 ? 1 : -1, rd.y > 0.0 ? 1 : -1, rd.z > 0.0 ? 1 : -1);
    float3 tDelta = fabs(inv);
    float t = max(tEnter, 0.0);
    float3 normal = float3(0.0, 1.0, 0.0);
    bool startInside = tEnter <= 0.0;
    if (!startInside) {
        // entry face normal
        if (tmin3.x >= tmin3.y && tmin3.x >= tmin3.z) normal = float3(-float(stepv.x), 0.0, 0.0);
        else if (tmin3.y >= tmin3.z) normal = float3(0.0, -float(stepv.y), 0.0);
        else normal = float3(0.0, 0.0, -float(stepv.z));
    }
    float3 p = origin + rd * (t + 1e-4);
    int3 cell = clamp(int3(floor(p)), int3(0), int3(MR_WORLD_X - 1, MR_WORLD_Y - 1, MR_WORLD_Z - 1));
    float3 stepPos = float3(rd.x > 0.0 ? 1.0 : 0.0, rd.y > 0.0 ? 1.0 : 0.0, rd.z > 0.0 ? 1.0 : 0.0);
    float3 tMax = (float3(cell) + stepPos - origin) * inv;
    bool first = true;
    bool skipFirst = skipSolidStart && startInside;

    for (uint i = 0u; i < maxSteps; ++i) {
        h.steps = i;
        if (t > tExit || !mr_inside_world(cell)) break;
        int3 brick = cell / MR_BRICK;
        uint occ = coarse.read(uint3(brick)).r;
        if (occ == 0u && !first) {
            float3 bmin = float3(brick * MR_BRICK);
            float3 bmax = bmin + float(MR_BRICK);
            float3 ex = (select(bmin, bmax, rd > 0.0) - origin) * inv;
            float exitT = min(min(ex.x, ex.y), ex.z);
            float yA = origin.y + rd.y * t;
            float yB = origin.y + rd.y * exitT;
            if (min(yA, yB) >= MR_GROUND_TOP) {
                // skip the whole empty brick; normal from the exit axis (P0-R2)
                normal = mr_exit_normal(ex, stepv);
                t = exitT;
                float3 q = origin + rd * (t + 1e-3);
                cell = int3(floor(q));
                // force the cell onto the far side of the exit plane (robust against float error)
                if (normal.x != 0.0) cell.x = stepv.x > 0 ? int(bmax.x) : int(bmin.x) - 1;
                else if (normal.y != 0.0) cell.y = stepv.y > 0 ? int(bmax.y) : int(bmin.y) - 1;
                else cell.z = stepv.z > 0 ? int(bmax.z) : int(bmin.z) - 1;
                tMax = (float3(cell) + stepPos - origin) * inv;
                continue;
            } else if (yA > MR_GROUND_TOP + 1e-3 && rd.y < 0.0) {
                // descend to the ground plane inside this brick, then step finely
                float tp = (MR_GROUND_TOP - origin.y) / rd.y;
                normal = float3(0.0, 1.0, 0.0);
                t = tp;
                float3 q = origin + rd * (t + 1e-3);
                cell = int3(int(floor(q.x)), MR_GROUND_Y, int(floor(q.z)));
                tMax = (float3(cell) + stepPos - origin) * inv;
                continue;
            }
        }
        uint mat = mr_mat_at(voxels, cell);
        if (mat != uint(MR_MAT_AIR) && !(first && skipFirst)) {
            h.hit = true;
            h.t = t;
            h.pos = origin + rd * t;
            h.normal = normal;
            h.material = mat;
            h.cell = cell;
            return h;
        }
        first = false;
        // fine DDA step
        if (tMax.x < tMax.y && tMax.x < tMax.z) {
            t = tMax.x; tMax.x += tDelta.x; cell.x += stepv.x;
            normal = float3(-float(stepv.x), 0.0, 0.0);
        } else if (tMax.y < tMax.z) {
            t = tMax.y; tMax.y += tDelta.y; cell.y += stepv.y;
            normal = float3(0.0, -float(stepv.y), 0.0);
        } else {
            t = tMax.z; tMax.z += tDelta.z; cell.z += stepv.z;
            normal = float3(0.0, 0.0, -float(stepv.z));
        }
    }
    h.t = min(t, maxDist);
    h.pos = origin + rd * h.t;
    return h;
}

// ---------------------------------------------------------------------------
// §3.1 per-voxel micro variation
// ---------------------------------------------------------------------------
inline float3 mr_voxel_jitter(float3 albedo, int3 voxel, float amp, bool high) {
    float3 v = float3(voxel);
    float j = mr_hash31(v) - 0.5;
    float3 c = albedo * (1.0 + 2.0 * j * amp);
    if (high) {
        float hj = (mr_hash31(v + 17.17) - 0.5) * 0.14;   // +-0.07 rad hue shift (YIQ)
        float Y = dot(c, float3(0.299, 0.587, 0.114));
        float I = dot(c, float3(0.596, -0.274, -0.322));
        float Q = dot(c, float3(0.211, -0.523, 0.312));
        float s = sin(hj);
        float co = cos(hj);
        float I2 = I * co - Q * s;
        float Q2 = I * s + Q * co;
        c = max(float3(Y + 0.956 * I2 + 0.621 * Q2,
                       Y - 0.272 * I2 - 0.647 * Q2,
                       Y - 1.106 * I2 + 1.703 * Q2), float3(0.0));
    }
    return c;
}

// ---------------------------------------------------------------------------
// §2 Glass curtain wall (window grid, lit rooms, curtains, Fresnel)
// ---------------------------------------------------------------------------
inline float3 mr_shade_glass(RayHit h, float3 rd, float3 skyRefl, float shadow, constant FrameUniforms &u) {
    float3 n = h.normal;
    float3 v = -rd;
    bool high = u.lookParams.w > 0.5;
    float dusk = u.shake.w;
    float2 uv = mr_face_uv(h.pos, n);
    float2 cellc = float2(uv.x / 1.5, uv.y / 3.0);
    float2 id = floor(cellc);
    float2 loc = fract(cellc);
    float tower = mr_hash21(floor(h.pos.xz / 24.0));
    float axis = fabs(n.x) > 0.5 ? 17.0 : 31.0;
    float aa = mr_aa_width(h.t, u.lookParams.x);
    float detail = 1.0 - smoothstep(140.0, 260.0, h.t);
    float mull = max(mr_line_mask(loc.x * 1.5, 0.12, aa), mr_line_mask((loc.x - 1.0) * 1.5, 0.12, aa));
    float spand = 1.0 - smoothstep(0.35 / 3.0 - aa / 3.0, 0.35 / 3.0 + aa / 3.0, loc.y);
    float frame = saturate(max(mull, spand));

    float rh = mr_hash31(float3(id, axis + tower * 7.0));
    float dk = smoothstep(0.1, 0.9, dusk);
    float litP = mix(0.35, 0.45, tower) * dk + 0.08 * (1.0 - dk);
    float lit = step(rh, litP);
    float kelvin = mr_hash31(float3(id.y, id.x, 91.7 + axis));
    float3 roomCol = mix(MR_WARM_2700K, MR_WARM_3600K, kelvin);
    float curtain = high ? step(mr_hash31(float3(id, 5.3 + axis)), 0.35) : 0.0;
    float curtainFrac = mix(0.25, 0.7, mr_hash31(float3(id, 8.1)));
    float curtainMask = curtain * smoothstep(1.0 - curtainFrac - 0.03, 1.0 - curtainFrac + 0.03, loc.y);
    float interior = mix(1.0, 0.45, smoothstep(0.15, 0.95, 1.0 - loc.y));
    float edgeFade = smoothstep(0.0, 0.18, min(loc.x, 1.0 - loc.x)) * smoothstep(0.0, 0.10, loc.y);
    float3 litCol = roomCol * interior * edgeFade * mix(1.0, 0.35, curtainMask) * 1.6;
    litCol *= mix(0.65, 1.0, mr_hash31(float3(id, 2.2)));

    float F = mr_schlick(dot(n, v), MR_GLASS_F0);
    float3 base = mix(MR_GLASS_DARK, MR_GLASS_TINT * 0.35, 0.5 + 0.5 * mr_hash31(float3(id, 3.7)));
    float3 col = mix(base, skyRefl, F) + skyRefl * 0.04;
    col = mix(col, litCol, lit * (1.0 - frame));
    if (high) {
        float3 hv = normalize(u.sunDir.xyz + v);
        col += u.sunColor.xyz * u.sunDir.w * pow(saturate(dot(n, hv)), 600.0) * 0.8 * F * shadow;
    }
    float sunLam = saturate(dot(n, u.sunDir.xyz));
    float3 frameCol = mix(MR_MULLION_COL, MR_SPANDREL_COL, step(0.5, spand));
    float3 frameLit = frameCol * (mr_hemi(n, u) + u.sunColor.xyz * u.sunDir.w * sunLam * shadow * 0.35);
    col = mix(col, frameLit, frame * detail);
    float3 avg = mix(base, skyRefl, F) + litCol * lit * 0.5;
    return mix(avg, col, detail);
}

// §3.2 red brick running bond
inline float3 mr_shade_brick(RayHit h, constant FrameUniforms &u, thread float &aoBoost) {
    float2 uv = mr_face_uv(h.pos, h.normal);
    float2 b = float2(uv.x / 0.5, uv.y / 0.25);
    float row = floor(b.y);
    b.x += 0.5 * fmod(fabs(row), 2.0);
    float2 cellId = floor(b);
    float2 fr = fract(b);
    float aa = mr_aa_width(h.t, u.lookParams.x);
    float2 mw = float2(0.04 / 0.5, 0.04 / 0.25);
    float2 aw = float2(aa / 0.5, aa / 0.25);
    float mx = 1.0 - smoothstep(mw.x - aw.x, mw.x + aw.x, min(fr.x, 1.0 - fr.x));
    float my = 1.0 - smoothstep(mw.y - aw.y, mw.y + aw.y, min(fr.y, 1.0 - fr.y));
    float mortar = saturate(max(mx, my)) * (1.0 - smoothstep(120.0, 220.0, h.t) * 0.7);
    if (fabs(h.normal.y) > 0.5) mortar *= 0.3;   // roofs / sills: mostly brick tone
    float3 brick = MR_BRICK_COL * (0.88 + 0.24 * mr_hash31(float3(cellId, h.normal.x * 3.0 + h.normal.z * 5.0)));
    brick = mr_voxel_jitter(brick, h.cell, 0.07, u.lookParams.w > 0.5);
    aoBoost = mortar * 0.12;
    return mix(brick, MR_MORTAR_COL, mortar);
}

// §3.3 concrete / viaduct pier: precast joints, tie holes, streaks
inline float3 mr_shade_concrete(RayHit h, uint mat, constant FrameUniforms &u) {
    float2 uv = mr_face_uv(h.pos, h.normal);
    if (fabs(h.normal.y) > 0.5) uv = h.pos.xz;
    float aa = mr_aa_width(h.t, u.lookParams.x);
    float2 pf = fract(uv / 3.0) * 3.0;
    float joint = max(mr_line_mask(pf.x, 0.05, aa), mr_line_mask(pf.y, 0.05, aa));
    joint = max(joint, max(mr_line_mask(pf.x - 3.0, 0.05, aa), mr_line_mask(pf.y - 3.0, 0.05, aa)));
    float tie = 0.0;
    if (u.lookParams.w > 0.5) {
        float2 hole = fract(uv / 1.5) - 0.5;
        tie = (1.0 - smoothstep(0.045 - aa, 0.045 + aa, length(hole * 1.5))) *
              step(0.5, mr_hash31(float3(floor(uv / 1.5), 4.4)) + 0.4);
    }
    float3 base = (mat == uint(MR_MAT_VIADUCT)) ? MR_PIER_COL : MR_CONCRETE_COL;
    base *= 0.94 + 0.12 * mr_vnoise(uv * 1.7 + float2(float(h.cell.x), float(h.cell.z)) * 0.37);
    if (mat == uint(MR_MAT_VIADUCT)) {
        float streak = mr_vnoise(float2(uv.x * 3.0, uv.y * 0.15));
        base = mix(base, MR_STAIN_COL, smoothstep(0.55, 0.9, streak) * 0.45);
    }
    base = mr_voxel_jitter(base, h.cell, 0.042, u.lookParams.w > 0.5);
    base *= 1.0 - 0.45 * joint - 0.55 * tie;
    return base;
}

// §3.4 warm-grey office facade with window bands
inline float3 mr_shade_office(RayHit h, float3 rd, float3 skyRefl, constant FrameUniforms &u, thread float3 &emis) {
    emis = float3(0.0);
    if (fabs(h.normal.y) > 0.5) {
        return mr_voxel_jitter(MR_OFFICE_COL * 0.9, h.cell, 0.04, false);
    }
    float2 uv = mr_face_uv(h.pos, h.normal);
    float fl = fract(uv.y / 4.0) * 4.0;
    float bandMask = smoothstep(0.95, 1.0, fl) * (1.0 - smoothstep(2.8, 2.85, fl));
    float px = fract(uv.x / 4.0) * 4.0;
    float pier = mr_line_mask(px, 1.0, 0.02) + mr_line_mask(px - 4.0, 1.0, 0.02);
    float win = bandMask * (1.0 - saturate(pier)) * (1.0 - smoothstep(120.0, 240.0, h.t) * 0.5);
    float3 wall = mr_voxel_jitter(MR_OFFICE_COL, h.cell, 0.04, u.lookParams.w > 0.5) *
                  (mr_hash21(float2(floor(uv.y / 12.0), 5.0)) > 0.66 ? 0.92 : 1.0);
    float F = mr_schlick(saturate(dot(h.normal, -rd)), 0.05);
    float3 glass = mix(MR_OFFICE_WIN, skyRefl, F);
    float lit = step(mr_hash31(float3(floor(uv.x / 2.0), floor(uv.y / 4.0), 9.0 + h.normal.x * 3.0)), 0.30 * u.shake.w);
    emis = lit * win * MR_WARM_2700K * 0.9;
    return mix(wall, glass, win);
}

// §3.5 road table (rect = xMin, zMin, xMaxExcl, zMaxExcl; axis 1 = runs along Z)
// flags: 1 = double yellow centre, 2 = runway centre dashes 12/18, 4 = single yellow taxi line.
inline bool mr_road_rect(int i, thread float4 &rect, thread int &axis, thread int &lanes, thread int &flags, thread int &ylev) {
    switch (i) {
        case 0:  rect = float4(0, 184, 512, 200);  axis = 0; lanes = 5; flags = 1; ylev = 4; return true;   // riverside_drive_north
        case 1:  rect = float4(0, 244, 512, 256);  axis = 0; lanes = 3; flags = 1; ylev = 4; return true;   // riverside_drive_south
        case 2:  rect = float4(248, 58, 264, 184); axis = 1; lanes = 4; flags = 1; ylev = 4; return true;   // cbd_axis_avenue
        case 3:  rect = float4(242, 260, 270, 512); axis = 1; lanes = 6; flags = 1; ylev = 4; return true;  // tank_boulevard_road
        case 4:  rect = float4(8, 100, 168, 112);  axis = 0; lanes = 3; flags = 1; ylev = 4; return true;   // commercial_neon_street
        case 5:  rect = float4(80, 24, 92, 184);   axis = 1; lanes = 3; flags = 1; ylev = 4; return true;   // commercial_cross_street
        case 6:  rect = float4(344, 110, 504, 122); axis = 0; lanes = 3; flags = 1; ylev = 4; return true;  // depot_service_road
        case 7:  rect = float4(288, 260, 296, 512); axis = 1; lanes = 2; flags = 0; ylev = 4; return true;  // airport_access_road
        case 8:  rect = float4(466, 272, 498, 506); axis = 1; lanes = 2; flags = 2; ylev = 4; return true;  // runway
        case 9:  rect = float4(446, 272, 466, 506); axis = 1; lanes = 1; flags = 4; ylev = 4; return true;  // taxiway
        case 10: rect = float4(236, 160, 254, 260); axis = 1; lanes = 3; flags = 0; ylev = 12; return true; // bridge deck west
        case 11: rect = float4(258, 160, 276, 260); axis = 1; lanes = 3; flags = 0; ylev = 12; return true; // bridge deck east
        case 12: rect = float4(229, 260, 241, 400); axis = 1; lanes = 2; flags = 0; ylev = -1; return true; // ramp west
        case 13: rect = float4(271, 260, 283, 400); axis = 1; lanes = 2; flags = 0; ylev = -1; return true; // ramp east
        default: return false;
    }
}
#define MR_ROAD_COUNT 14

inline int mr_road_at(float2 p, int vy, thread float4 &rect, thread int &axis, thread int &lanes, thread int &flags) {
    int found = -1;
    int count = 0;
    for (int i = 0; i < MR_ROAD_COUNT; ++i) {
        float4 r; int ax; int ln; int fl; int yl;
        if (!mr_road_rect(i, r, ax, ln, fl, yl)) continue;
        if (yl >= 0 && yl != vy) continue;
        if (p.x >= r.x && p.x < r.z && p.y >= r.y && p.y < r.w) {
            if (found < 0) { found = i; rect = r; axis = ax; lanes = ln; flags = fl; }
            count += 1;
        }
    }
    return count > 1 ? -2 : found;   // -2 = intersection box (no lane paint)
}

inline float3 mr_shade_ground(RayHit h, uint mat, constant FrameUniforms &u, texture3d<uint, access::sample> voxels) {
    float aa = mr_aa_width(h.t, u.lookParams.x);
    float2 xz = h.pos.xz;
    bool high = u.lookParams.w > 0.5;
    float4 R = float4(0.0);
    int axis = 0; int lanes = 1; int flags = 0;
    int ri = mr_road_at(xz, h.cell.y, R, axis, lanes, flags);
    float3 col;
    if (mat == uint(MR_MAT_ASPHALT)) {
        float grain = 0.90 + 0.20 * mr_hash31(floor(h.pos * 8.0));
        float patchv = 0.97 + 0.06 * mr_vnoise(xz);
        float sparkle = high ? step(0.985, mr_hash31(floor(h.pos * 16.0) + 3.1)) * 0.16 * (1.0 - smoothstep(30.0, 90.0, h.t)) : 0.0;
        col = mr_voxel_jitter(MR_ASPHALT_COL, h.cell, 0.04, high) * grain * patchv + sparkle;
        if (ri >= 0 && h.normal.y > 0.5) {
            float w = (axis == 1) ? (R.z - R.x) : (R.w - R.y);
            float c = (axis == 1) ? (xz.x - 0.5 * (R.x + R.z)) : (xz.y - 0.5 * (R.y + R.w));
            float a = (axis == 1) ? xz.y : xz.x;
            float mark = 0.0;
            float3 mc = MR_STRIPE_COL;
            if ((flags & 1) != 0) {
                float dy = max(mr_line_mask(c - 0.15, 0.12, aa), mr_line_mask(c + 0.15, 0.12, aa));
                if (dy > mark) { mark = dy; mc = MR_YELLOW_COL; }
            }
            if ((flags & 4) != 0) {
                float sy = mr_line_mask(c, 0.2, aa);
                if (sy > mark) { mark = sy; mc = MR_YELLOW_COL; }
            }
            if ((flags & 2) != 0) {
                float dash = step(fract(a / 30.0), 0.4);                 // 12 m dash / 18 m gap
                float cl = mr_line_mask(c, 0.9, aa) * dash;
                if (cl > mark) { mark = cl; mc = MR_STRIPE_COL; }
                float thr = (a - R.y < 12.0 || R.w - a < 12.0) ? 1.0 : 0.0;   // threshold bars
                float bars = thr * step(0.5, fract(c / 3.0)) * step(fabs(c), 0.5 * w - 2.0);
                if (bars > mark) { mark = bars; mc = MR_STRIPE_COL; }
            }
            float laneW = w / float(max(lanes, 1));
            for (int k = 1; k < lanes; ++k) {
                float lc = float(k) * laneW - 0.5 * w;
                if (fabs(lc) < 0.5) continue;
                float dash = step(fract(a / 6.0), 0.5);
                float m = mr_line_mask(c - lc, 0.15, aa) * dash;
                if (m > mark) { mark = m; mc = MR_STRIPE_COL; }
            }
            float edge = max(mr_line_mask(c - (0.5 * w - 0.3), 0.12, aa), mr_line_mask(c + (0.5 * w - 0.3), 0.12, aa));
            if (edge > mark) { mark = edge; mc = MR_STRIPE_COL; }
            mark *= 0.92 * (1.0 - smoothstep(180.0, 320.0, h.t) * 0.8) * (0.85 + 0.15 * mr_hash31(floor(h.pos * 6.0)));
            col = mix(col, mc, mark);
        }
        // curb seam where the neighbour is sidewalk
        float2 lf = fract(h.pos.xz);
        float edgeD = min(min(lf.x, 1.0 - lf.x), min(lf.y, 1.0 - lf.y));
        int3 nb = h.cell + int3(lf.x < 0.5 ? -1 : 1, 0, 0);
        int3 nb2 = h.cell + int3(0, 0, lf.y < 0.5 ? -1 : 1);
        bool curb = (ri < 0) && (mr_mat_at(voxels, nb) == uint(MR_MAT_SIDEWALK) || mr_mat_at(voxels, nb2) == uint(MR_MAT_SIDEWALK));
        col *= 1.0 - 0.45 * (curb ? (1.0 - smoothstep(0.0, 0.06 + aa, edgeD)) : 0.0);
    } else {
        col = mr_voxel_jitter(MR_SIDEWALK_COL, h.cell, 0.04, high) * (0.95 + 0.1 * mr_vnoise(xz * 3.0));
        if (ri >= 0 && h.normal.y > 0.5) {
            // zebra crosswalk: 1 m bars running along the road axis
            float c = (axis == 1) ? (xz.x - R.x) : (xz.y - R.y);
            float stripe = step(fract(c / 1.0), 0.5);
            col = mix(MR_ASPHALT_COL * 1.1, MR_STRIPE_COL, stripe) * (0.92 + 0.08 * mr_hash31(floor(h.pos * 8.0)));
        } else if (h.normal.y > 0.5) {
            float2 sp = fract(xz / 2.0) * 2.0;
            float j = max(mr_line_mask(sp.x, 0.04, aa), mr_line_mask(sp.y, 0.04, aa));
            col *= 1.0 - 0.3 * j;
        }
    }
    return col;
}

// ---------------------------------------------------------------------------
// §4.1 micro-bevel, §4.2 smooth corner AO, §4.3 contact shadow
// ---------------------------------------------------------------------------
inline void mr_face_tangents(float3 n, thread int3 &ta, thread int3 &tb) {
    if (fabs(n.x) > 0.5) { ta = int3(0, 1, 0); tb = int3(0, 0, 1); }
    else if (fabs(n.y) > 0.5) { ta = int3(1, 0, 0); tb = int3(0, 0, 1); }
    else { ta = int3(1, 0, 0); tb = int3(0, 1, 0); }
}
inline float3 mr_bevel_normal(RayHit h, texture3d<uint, access::sample> voxels, float pixelAngle, thread float &edgeW) {
    float3 n = h.normal;
    float3 uvw = fract(h.pos);
    int3 ta; int3 tb;
    mr_face_tangents(n, ta, tb);
    float2 p = float2(dot(uvw, float3(ta)), dot(uvw, float3(tb)));
    float2 d = min(p, 1.0 - p);
    int sx = p.x < 0.5 ? -1 : 1;
    int sy = p.y < 0.5 ? -1 : 1;
    float aa = max(0.06, mr_aa_width(h.t, pixelAngle));
    bool ea = !mr_solid(voxels, h.cell + ta * sx);
    bool eb = !mr_solid(voxels, h.cell + tb * sy);
    float wa = ea ? saturate(1.0 - d.x / aa) : 0.0;
    float wb = eb ? saturate(1.0 - d.y / aa) : 0.0;
    edgeW = wa + wb;
    float3 nn = n + float3(ta * sx) * wa * 0.55 + float3(tb * sy) * wb * 0.55;
    return normalize(nn);
}
inline float mr_corner_ao(bool s1, bool s2, bool c) {
    return (s1 && s2) ? 0.0 : (3.0 - float(s1) - float(s2) - float(c)) / 3.0;
}
inline float mr_voxel_ao(RayHit h, texture3d<uint, access::sample> voxels, constant FrameUniforms &u) {
    float3 n = h.normal;
    float3 uvw = fract(h.pos);
    int3 ta; int3 tb;
    mr_face_tangents(n, ta, tb);
    float2 q = float2(dot(uvw, float3(ta)), dot(uvw, float3(tb)));
    int3 b = h.cell + int3(n);
    bool high = u.lookParams.w > 0.5;
    bool e_n = mr_solid(voxels, b - tb);
    bool e_s = mr_solid(voxels, b + tb);
    bool e_w = mr_solid(voxels, b - ta);
    bool e_e = mr_solid(voxels, b + ta);
    bool c_nw = high ? mr_solid(voxels, b - ta - tb) : false;
    bool c_ne = high ? mr_solid(voxels, b + ta - tb) : false;
    bool c_sw = high ? mr_solid(voxels, b - ta + tb) : false;
    bool c_se = high ? mr_solid(voxels, b + ta + tb) : false;
    float a00 = mr_corner_ao(e_w, e_n, c_nw);
    float a10 = mr_corner_ao(e_e, e_n, c_ne);
    float a01 = mr_corner_ao(e_w, e_s, c_sw);
    float a11 = mr_corner_ao(e_e, e_s, c_se);
    float ao = mix(mix(a00, a10, q.x), mix(a01, a11, q.x), q.y);
    ao = ao * ao * (3.0 - 2.0 * ao);
    float res = mix(1.0 - u.lookParams.y, 1.0, ao);
    return mix(res, mix(1.0, res, 0.5), smoothstep(200.0, 400.0, h.t));
}
inline float mr_contact_shadow(RayHit h, texture3d<uint, access::sample> voxels, float3 L, bool high) {
    float3 o = h.pos + h.normal * 0.02;
    float s = 1.0;
    if (high) {
        for (int i = 1; i <= 3; ++i) {
            if (mr_solid(voxels, int3(floor(o + L * (0.45 * float(i)))))) {
                s = min(s, 1.0 - 0.28 * float(4 - i));
            }
        }
    } else {
        if (mr_solid(voxels, int3(floor(o + L * 0.9)))) s = 0.55;
    }
    return s;
}

// Sun shadow: same DDA as primary rays (P1-L2: 320 m / 96 steps HIGH, 200 m / 48 steps MED;
// no more 0.85 "occupied brick" grey patches). 2 stable jittered rays inside the penumbra cone on HIGH.
inline float mr_sun_shadow(RayHit h, constant FrameUniforms &u,
                           texture3d<uint, access::sample> voxels, texture3d<uint, access::sample> coarse) {
    float3 L = u.sunDir.xyz;
    float3 o = h.pos + h.normal * u.shadowParams.y;
    uint steps = max(u.shadowSamples, 1u);
    float maxD = u.shadowParams.x;
    bool high = u.lookParams.w > 0.5;
    float3 t1 = normalize(cross(L, float3(0.0, 1.0, 0.0)));
    float3 t2 = cross(L, t1);
    float cone = u.sunColor.w;
    float sum = 0.0;
    int rays = high ? 2 : 1;
    for (int r = 0; r < rays; ++r) {
        float a = mr_hash31(floor(h.pos * 8.0) + float(r) * 7.13) * 6.2831853;
        float rr = (r == 0 && !high) ? 0.0 : cone * sqrt(mr_hash31(floor(h.pos * 8.0) + 3.7 + float(r)));
        float3 Lj = normalize(L + (t1 * cos(a) + t2 * sin(a)) * rr);
        RayHit s = mr_trace_voxels(o, Lj, maxD, steps, voxels, coarse, false);
        sum += s.hit ? 0.0 : 1.0;
    }
    return sum / float(rays);
}

// Cheap lighting for reflected hits (P1-L3: reflections are lit + fogged, not flat albedo)
inline float3 mr_shade_simple(RayHit h, float3 rd, float y0, constant FrameUniforms &u, constant MaterialGPU *materials) {
    uint mid = min(h.material, uint(MR_MAX_MATERIALS - 1));
    MaterialGPU m = materials[mid];
    float ndl = saturate(dot(h.normal, u.sunDir.xyz));
    float3 albedo = m.albedo.xyz;
    if (h.material == uint(MR_MAT_GLASS)) albedo = MR_GLASS_TINT * 0.4;
    float3 c = albedo * (mr_hemi(h.normal, u) + u.sunColor.xyz * u.sunDir.w * ndl * 0.85) + m.emissive.xyz * m.props.z;
    return mr_apply_fog(c, rd, h.t, y0, u);
}

// ---------------------------------------------------------------------------
// Full surface shading for primary hits (§8 integration order)
// ---------------------------------------------------------------------------
inline float3 mr_shade_hit(
    RayHit hit,
    float3 rd,
    float3 camPos,
    constant FrameUniforms &u,
    constant MaterialGPU *materials,
    constant PointLightGPU *lights,
    texture3d<uint, access::sample> voxels,
    texture3d<uint, access::sample> coarse)
{
    uint mid = min(hit.material, uint(MR_MAX_MATERIALS - 1));
    MaterialGPU mat = materials[mid];
    bool high = u.lookParams.w > 0.5;
    float3 L = u.sunDir.xyz;
    float3 N = hit.normal;

    // shadows
    float shadow = 1.0;
    if ((u.flags & MR_FLAG_SOFT_SHADOW) != 0u && dot(N, L) > 0.0) {
        shadow = mr_sun_shadow(hit, u, voxels, coarse);
    }
    float contact = (dot(N, L) > 0.0) ? mr_contact_shadow(hit, voxels, L, high) : 1.0;
    float ao = 1.0;
    if ((u.flags & MR_FLAG_AO) != 0u) ao = mr_voxel_ao(hit, voxels, u);

    // bevel (lighting normal only)
    float edgeW = 0.0;
    float3 nL = N;
    if (high ? (hit.t < u.shadowParams.w) : (hit.t < 80.0)) nL = mr_bevel_normal(hit, voxels, u.lookParams.x, edgeW);

    // reflection direction / sky
    float3 rdir = reflect(rd, N);
    float3 skyR = high ? mr_sky_color(rdir, u) : mix(float3(0.8308, 0.3916, 0.1878), float3(0.9131, 0.4621, 0.1946), saturate(rdir.y * 1.5));

    float3 albedo;
    float3 extraEmis = float3(0.0);
    float aoBoost = 0.0;
    uint m = hit.material;
    if (m == uint(MR_MAT_GLASS)) {
        float3 refl = skyR;
        if ((u.flags & MR_FLAG_REFLECTIONS) != 0u && u.reflectionSteps > 0u && hit.t < 260.0) {
            RayHit rh = mr_trace_voxels(hit.pos + N * 0.05, rdir, 220.0, u.reflectionSteps, voxels, coarse, false);
            if (rh.hit) refl = mr_shade_simple(rh, rdir, hit.pos.y, u, materials);
        }
        float3 g = mr_shade_glass(hit, rd, refl, shadow * contact, u) * mix(1.0, ao, 0.6);
        return mr_apply_fog(g, rd, hit.t, camPos.y, u);
    } else if (m == uint(MR_MAT_ASPHALT) || m == uint(MR_MAT_SIDEWALK)) {
        albedo = mr_shade_ground(hit, m, u, voxels);
    } else if (m == uint(MR_MAT_CONCRETE) || m == uint(MR_MAT_VIADUCT)) {
        albedo = mr_shade_concrete(hit, m, u);
    } else if (m == uint(MR_MAT_BRICK)) {
        albedo = mr_shade_brick(hit, u, aoBoost);
    } else if (m == uint(MR_MAT_OFFICE)) {
        albedo = mr_shade_office(hit, rd, skyR, u, extraEmis);
    } else {
        albedo = mr_voxel_jitter(mat.albedo.xyz, hit.cell, max(mat.props.w * 0.7, 0.04), high);
        if (m == uint(MR_MAT_GRASS) && N.y > 0.5) {
            albedo *= 0.85 + 0.3 * mr_vnoise(hit.pos.xz * 0.7);
        }
    }

    float ndl = saturate(dot(nL, L));
    float3 sun = u.sunColor.xyz * u.sunDir.w;
    float3 col = albedo * (sun * ndl * shadow * contact + mr_hemi(nL, u) * ao) * (1.0 - aoBoost);
    col += mat.emissive.xyz * mat.props.z + extraEmis;

    // point lights (explosions)
    uint lc = min(u.lightCount, uint(MR_MAX_LIGHTS));
    for (uint i = 0u; i < lc; ++i) {
        float3 toL = lights[i].positionRadius.xyz - hit.pos;
        float dist = length(toL);
        float radius = max(lights[i].positionRadius.w, 0.01);
        float att = saturate(1.0 - dist / radius);
        att *= att;
        col += albedo * lights[i].colorIntensity.xyz * lights[i].colorIntensity.w * att *
               saturate(dot(nL, toL / max(dist, 1e-3)));
    }

    // specular (P2-R2: multiplied by N.L and shadow) + bevel edge highlight
    float metallic = mat.props.x;
    float rough = max(mat.albedo.w, 0.04);
    float3 Hh = normalize(L - rd);
    float3 F0 = mix(float3(0.04), albedo, metallic);
    float sp = pow(saturate(dot(nL, Hh)), mix(8.0, 128.0, 1.0 - rough)) * ndl * shadow;
    col += F0 * sp * sun * 0.25;
    col += sun * pow(saturate(dot(nL, Hh)), 24.0) * 0.25 * 0.04 * edgeW * shadow;

    // cheap metal sky reflection (steel / HVAC / tanks): F0-weighted, no flat 0.65 mirror
    if (metallic > 0.3) {
        float F = mr_schlick(dot(N, -rd), 0.04);
        col = mix(col, skyR * mix(float3(1.0), albedo * 2.0, metallic) * 0.6, F * mat.props.y);
    }
    return mr_apply_fog(col, rd, hit.t, camPos.y, u);
}

// ---------------------------------------------------------------------------
// §5 Water: analytic plane y = MR_WATER_Y, flush with the voxel quay tops, same code
// for river, park pond, fountain basin and the open bay (no 1 m step at the grid edge).
// ---------------------------------------------------------------------------
inline float3 mr_wave_normal(float2 xz, float time, float fade, bool high) {
    float2 dA = float2(0.90, 0.44);
    float2 dB = float2(-0.50, 0.87);
    float kA = 2.0 * M_PI_F / 24.0;
    float kB = 2.0 * M_PI_F / 9.0;
    float pA = dot(dA, xz) * kA - time * 1.2 * kA;
    float pB = dot(dB, xz) * kB - time * 0.8 * kB;
    float ampA = 0.35 * 0.5;
    float ampB = 0.12 * 0.5;
    float2 grad = dA * (ampA * kA * cos(pA)) + dB * (ampB * kB * cos(pB));
    grad += 0.35 * (dA * (ampA * kA * 0.6 * cos(pA * 2.1 + 1.3)) + dB * (ampB * kB * 0.6 * cos(pB * 1.9 + 0.7)));
    if (high) {
        float2 dC = float2(0.20, -0.98);
        float kC = 2.0 * M_PI_F / 1.6;
        grad += dC * (0.012 * kC * cos(dot(dC, xz) * kC - time * 2.4 * kC + mr_hash21(floor(xz * 0.5)) * 6.28));
    }
    grad *= 1.0 - fade;
    return normalize(float3(-grad.x, 1.0, -grad.y));
}
inline float mr_dist_ggx(float NoH, float a) {
    float a2 = a * a;
    float d = NoH * NoH * (a2 - 1.0) + 1.0;
    return a2 / (M_PI_F * d * d);
}
inline float3 mr_shade_water(float3 ro, float3 rd, float t, float shoreMask,
                             constant FrameUniforms &u, constant MaterialGPU *materials,
                             texture3d<uint, access::sample> voxels, texture3d<uint, access::sample> coarse) {
    bool high = u.lookParams.w > 0.5;
    float time = u.cameraPos.w;
    float3 p = ro + rd * t;
    float fade = smoothstep(250.0, 900.0, t);
    float3 n = mr_wave_normal(p.xz, time, fade, high);
    float3 v = -rd;
    float F = 0.02 + 0.98 * pow(1.0 - saturate(dot(n, v)), 5.0);
    float shore = shoreMask * 64.0;
    float depth = mix(0.3, 18.0, saturate(shore / 40.0));
    float3 body = mix(MR_WATER_DEEP, MR_WATER_SHALLOW, exp(-depth / 6.0));
    body = mix(MR_SEABED_COL * 0.6, body, 1.0 - exp(-depth / 1.2));

    float3 rr = reflect(rd, n);
    rr.y = fabs(rr.y);
    float3 refl = mr_sky_color(rr, u);
    if ((u.flags & MR_FLAG_REFLECTIONS) != 0u || !high) {
        uint ws = u.waterReflectSteps;
        if (ws > 0u && t < 500.0) {
            RayHit rh = mr_trace_voxels(p + float3(0.0, 0.05, 0.0), rr, 300.0, ws, voxels, coarse, false);
            if (rh.hit) refl = mix(refl, mr_shade_simple(rh, rr, p.y, u, materials), 0.85);
        }
    }
    float3 sunLit = body * (0.25 + 0.75 * saturate(dot(n, u.sunDir.xyz) * 0.5 + 0.5)) * (u.ambientSky.w + 0.4);
    float3 col = mix(sunLit, refl, F);
    float3 hv = normalize(u.sunDir.xyz + v);
    float NoH = saturate(dot(n, hv));
    float a = high ? mix(0.05, 0.16, fade) : 0.12;
    float glint = mr_dist_ggx(NoH, a) * F * saturate(dot(n, u.sunDir.xyz)) * 0.08;
    float sparkle = high ? mix(0.6, 1.8, smoothstep(0.62, 0.95, mr_vnoise(p.xz * 1.7 + time * 0.6))) : 1.0;
    col += u.sunColor.xyz * u.sunDir.w * glint * sparkle;
    float fo = 1.0 - smoothstep(0.2, 2.5, shore + (mr_vnoise(p.xz * 0.9 + time * 0.15) - 0.5) * 1.2);
    fo *= 0.55 + 0.45 * sin(shore * 2.2 - time * 1.6);
    col = mix(col, MR_FOAM_COL * (u.ambientSky.w + 0.5), saturate(fo) * 0.9);
    return col;
}

#endif
