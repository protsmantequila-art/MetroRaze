//
//  Particles.metal — GPU particle simulation + point-sprite rendering.
//  Rendering happens in its own pass AFTER the scene pass: the hardware depth buffer is
//  loaded for the depth test (lessEqual, no write) and the linear view-depth target of the
//  scene pass is bound as a plain texture (no read/write hazard — v1-audit P1-L8).
//  v3.0: runtime grid bounds (sim.grid), ground/water floor (sim.env), tornado Rankine vortex
//  (sim.vortex), new kinds: water jets, glass shards, ground-hugging dust surge, funnel dust.
//
#include <metal_stdlib>
#include "SharedTypes.h"
using namespace metal;

inline float mr_hash_f(uint n) {
    n ^= n >> 16; n *= 0x7feb352du; n ^= n >> 15; n *= 0x846ca68bu; n ^= n >> 16;
    return float(n) * (1.0 / 4294967296.0);
}

inline bool mr_particle_solid(texture3d<uint, access::sample> voxels, float3 posM, constant ParticleSimUniforms &sim) {
    float vs = max(sim.grid.w, 0.01);
    int3 c = int3(floor(posM / vs));
    int3 dims = int3(sim.grid.xyz / vs + 0.5);
    if (c.x < 0 || c.y < 0 || c.z < 0 || c.x >= dims.x || c.y >= dims.y || c.z >= dims.z) return false;
    uint mat = voxels.read(uint3(c)).r & MR_MAT_MASK;
    return mat != uint(MR_MAT_AIR);
}

// Rankine vortex (tornado): tangential speed peaks at the core radius, inflow + updraft near the axis.
inline float3 mr_vortex_wind(float3 p, constant ParticleSimUniforms &sim) {
    float strength = sim.vortex.w;
    if (strength <= 0.0) return float3(0.0);
    float3 axis = sim.vortex.xyz;
    float2 d = p.xz - axis.xz;
    float r = max(length(d), 0.05);
    float Rc = max(sim.vortexShape.x, 0.1);
    float vmax = sim.vortexShape.y;
    float vt = (r < Rc) ? vmax * r / Rc : vmax * Rc / r;
    float2 tang = float2(-d.y, d.x) / r;
    float2 radial = -d / r;
    float h = saturate((p.y - axis.y) / max(sim.vortexShape.w, 1.0));
    float reach = 1.0 - smoothstep(Rc * 2.5, Rc * 4.0, r);
    float up = sim.vortexShape.z * exp(-r / (Rc * 1.5)) * (1.0 - h);
    float3 w = float3(tang.x * vt + radial.x * vt * 0.35, up, tang.y * vt + radial.y * vt * 0.35);
    return w * reach * strength;
}

kernel void particle_simulate(
    device ParticleGPU *particles [[buffer(MR_BUF_PARTICLES)]],
    constant EmitterGPU *emitters [[buffer(MR_BUF_EMITTERS)]],
    constant ParticleSimUniforms &sim [[buffer(MR_BUF_SIM)]],
    texture3d<uint, access::sample> voxels [[texture(MR_TEX_VOXELS)]],
    uint id [[thread_position_in_grid]])
{
    if (id >= sim.capacity) return;
    ParticleGPU p = particles[id];

    for (uint e = 0u; e < sim.emitterCount; ++e) {
        EmitterGPU em = emitters[e];
        if (em.count == 0u) continue;
        uint end = em.start + em.count;
        bool inRange = (end <= sim.capacity) ? (id >= em.start && id < end)
                                             : (id >= em.start || id < end - sim.capacity);
        if (inRange) {
            uint seed = em.seed ^ (id * 747796405u) ^ sim.frameIndex;
            float3 rnd = float3(mr_hash_f(seed), mr_hash_f(seed + 1u), mr_hash_f(seed + 2u));
            float3 dir = normalize(rnd * 2.0 - 1.0 + float3(1e-4, 0.0, 0.0));
            float life = mix(em.sizeLife.z, em.sizeLife.w, mr_hash_f(seed + 3u));
            float3 org = em.originRadius.xyz + dir * em.originRadius.w * mr_hash_f(seed + 4u);
            float3 vel0 = em.velocitySpread.xyz + dir * em.velocitySpread.w * mr_hash_f(seed + 5u);
            if (em.kind == uint(MR_PK_SURGE)) {
                // ground-hugging ring: start on a flat disc, velocity radial in xz, small lift
                float2 rd2 = normalize(dir.xz + float2(1e-4, 0.0));
                org = float3(em.originRadius.x + rd2.x * em.originRadius.w * mr_hash_f(seed + 4u), em.originRadius.y,
                             em.originRadius.z + rd2.y * em.originRadius.w * mr_hash_f(seed + 4u));
                float sp = em.velocitySpread.w * mix(0.6, 1.0, mr_hash_f(seed + 7u));
                vel0 = float3(rd2.x * sp, fabs(dir.y) * 0.8, rd2.y * sp);
            } else if (em.kind == uint(MR_PK_FUNNEL)) {
                float ang = mr_hash_f(seed + 8u) * 6.2831853;
                float hh = mr_hash_f(seed + 9u);
                float rr = em.originRadius.w * (0.25 + 0.75 * hh);
                org = float3(em.originRadius.x + cos(ang) * rr, em.originRadius.y + hh * sim.vortexShape.w,
                             em.originRadius.z + sin(ang) * rr);
                vel0 = float3(0.0);
            }
            p.positionLife = float4(org, life);
            p.velocityMax = float4(vel0, life);
            p.color = em.color;
            float size = mix(em.sizeLife.x, em.sizeLife.y, mr_hash_f(seed + 6u));
            float drag = 0.6;
            float buoy = 0.0;
            if (em.kind == uint(MR_PK_SMOKE)) { drag = 1.4; buoy = 4.0; }
            else if (em.kind == uint(MR_PK_FIRE)) { drag = 1.4; buoy = 4.0; }
            else if (em.kind == uint(MR_PK_SURGE)) { drag = 0.45; buoy = 0.6; }
            else if (em.kind == uint(MR_PK_FUNNEL)) { drag = 2.0; buoy = 0.0; }
            else if (em.kind == uint(MR_PK_WATER)) { drag = 0.25; buoy = 0.0; }
            else if (em.kind == uint(MR_PK_GLASS)) { drag = 0.15; buoy = 0.0; }
            p.params = float4(size, float(em.kind), drag, buoy);
        }
    }

    if (p.positionLife.w <= 0.0) {
        particles[id] = p;
        return;
    }

    float dt = sim.gravityDt.w;
    float vs = max(sim.grid.w, 0.01);
    float3 vel = p.velocityMax.xyz;
    float3 pos = p.positionLife.xyz;
    int kind = int(p.params.y + 0.5);
    bool light = (kind == MR_PK_SMOKE || kind == MR_PK_FIRE || kind == MR_PK_SURGE || kind == MR_PK_FUNNEL);
    vel += sim.gravityDt.xyz * dt * (light ? 0.15 : 1.0);
    vel += sim.wind.xyz * dt * (light ? 1.0 : 0.15);
    float3 vw = mr_vortex_wind(pos, sim);
    if (kind == MR_PK_FUNNEL) {
        vel = mix(vel, vw, saturate(dt * 6.0));
    } else {
        vel += (vw - vel) * saturate(dt * (light ? 2.5 : 0.6)) * (length(vw) > 0.01 ? 1.0 : 0.0);
    }
    vel.y += p.params.w * dt;
    vel *= exp(-p.params.z * dt);
    if (kind == MR_PK_SURGE) {
        // keep the dust wave hugging the ground: pull toward ~1.2 m above the local floor
        float target = sim.env.x + 1.2;
        vel.y += (target - pos.y) * 1.5 * dt;
    }
    float3 newPos = pos + vel * dt;

    // Voxel collision with per-axis reflection (P2-R4)
    if (mr_particle_solid(voxels, newPos, sim)) {
        int3 oldCell = int3(floor(pos / vs));
        int3 newCell = int3(floor(newPos / vs));
        if (newCell.x != oldCell.x && !mr_particle_solid(voxels, float3(pos.x, newPos.y, newPos.z), sim)) { vel.x = -vel.x * 0.35; newPos.x = pos.x; }
        else if (newCell.z != oldCell.z && !mr_particle_solid(voxels, float3(newPos.x, newPos.y, pos.z), sim)) { vel.z = -vel.z * 0.35; newPos.z = pos.z; }
        else { vel.y = fabs(vel.y) * 0.35; vel.xz *= 0.55; newPos.y = max(pos.y, (float(newCell.y) + 1.02) * vs); }
        if (kind == MR_PK_SMOKE) p.positionLife.w *= 0.5;
        if (kind == MR_PK_WATER) { vel *= 0.3; p.positionLife.w = min(p.positionLife.w, 0.4); }
    }
    float floorY = sim.env.y > -100.0 ? max(sim.env.y, -1000.0) : sim.env.x;
    if (newPos.y < floorY) {
        newPos.y = floorY + 0.02;
        vel.y = fabs(vel.y) * (kind == MR_PK_GLASS ? 0.25 : 0.2);
        vel.xz *= 0.5;
        if (kind == MR_PK_SMOKE || kind == MR_PK_FIRE) p.positionLife.w = min(p.positionLife.w, 0.05);
        if (kind == MR_PK_WATER) p.positionLife.w = min(p.positionLife.w, 0.25);
    }

    p.positionLife.xyz = newPos;
    p.positionLife.w -= dt;
    p.velocityMax.xyz = vel;

    float life01 = saturate(p.positionLife.w / max(p.velocityMax.w, 1e-3));
    if (kind == MR_PK_SMOKE) {
        p.color.w = life01 * life01 * 0.85;
        p.params.x += dt * 1.6;
    } else if (kind == MR_PK_FIRE) {
        p.color.xyz = mix(float3(1.0, 0.2, 0.02), float3(1.0, 0.85, 0.2), life01);
        p.color.w = life01;
    } else if (kind == MR_PK_SURGE) {
        p.color.w = life01 * 0.7;
        p.params.x += dt * 1.2;
    } else if (kind == MR_PK_FUNNEL) {
        p.color.w = min(life01 * 3.0, 1.0) * 0.8;
    } else {
        p.color.w = life01;
    }
    particles[id] = p;
}

struct ParticleVSOut {
    float4 position [[position]];
    float4 color;
    float viewDepth;
    float size;
    float kind;
    float pointSize [[point_size]];
};

vertex ParticleVSOut particle_vs(
    uint vid [[vertex_id]],
    const device ParticleGPU *particles [[buffer(MR_BUF_PARTICLES)]],
    constant FrameUniforms &u [[buffer(MR_BUF_FRAME)]])
{
    // one point per particle: drawPrimitives(.point, vertexCount: MR_PARTICLE_COUNT)
    ParticleGPU p = particles[vid];
    ParticleVSOut o;
    o.kind = p.params.y;
    o.size = p.params.x;
    if (p.positionLife.w <= 0.0) {
        o.position = float4(0.0, 0.0, 2.0, 1.0);   // outside the [0,1] depth range -> clipped
        o.color = float4(0.0);
        o.viewDepth = 0.0;
        o.pointSize = 1.0;
        return o;
    }
    float4 clip = u.viewProj * float4(p.positionLife.xyz, 1.0);
    o.position = clip;
    o.color = p.color;
    float dist = max(clip.w, 0.1);
    o.viewDepth = dist;
    // P1-L7: projected pixel size = size * (0.5 * H / tan(fov/2)) / depth
    o.pointSize = clamp(p.params.x * u.camForward.w / dist, 1.0, 256.0);
    return o;
}

struct ParticleFSOut {
    float4 color [[color(0)]];
};

fragment ParticleFSOut particle_fs(
    ParticleVSOut in [[stage_in]],
    float2 pc [[point_coord]],
    constant FrameUniforms &u [[buffer(MR_BUF_FRAME)]],
    texture2d<float, access::sample> sceneDepth [[texture(MR_TEX_DEPTH)]])
{
    ParticleFSOut o;
    float2 d = pc * 2.0 - 1.0;
    float r2 = dot(d, d);
    if (r2 > 1.0) discard_fragment();
    float alpha = in.color.w * saturate(1.0 - r2);
    // Soft depth fade against the scene's linear view depth (same semantics as clip.w).
    float2 uv = in.position.xy * u.resolution.zw;
    constexpr sampler s(address::clamp_to_edge, filter::nearest);
    float sceneZ = sceneDepth.sample(s, uv).r;
    float soft = saturate((sceneZ - in.viewDepth) / max(in.size * 0.5, 0.25));
    alpha *= soft;
    int kind = int(in.kind + 0.5);
    float glow = (kind == MR_PK_SPARK) ? 4.0 : ((kind == MR_PK_FIRE) ? 3.0 : 1.0);
    float coverage = (kind == MR_PK_SMOKE || kind == MR_PK_SURGE || kind == MR_PK_FUNNEL) ? 1.0 : 0.35;
    if (kind == MR_PK_GLASS) {
        // glass shards: hard-edged glint that flickers as the shard tumbles
        float tw = mr_hash_f(uint(in.position.x * 7.0 + in.position.y * 13.0) ^ (u.frameIndex / 3u));
        glow = 1.0 + 5.0 * step(0.8, tw);
        alpha = in.color.w * step(r2, 0.6) * soft;
        coverage = 0.8;
    } else if (kind == MR_PK_WATER) {
        coverage = 0.6;
    }
    // premultiplied alpha output (blend: one, oneMinusSourceAlpha)
    o.color = float4(in.color.xyz * glow * alpha, alpha * coverage);
    return o;
}
