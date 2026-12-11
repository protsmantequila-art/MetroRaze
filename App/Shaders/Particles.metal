//
//  Particles.metal — GPU particle simulation + point-sprite rendering.
//  Rendering happens in its own pass AFTER the scene pass: the hardware depth buffer is
//  loaded for the depth test (lessEqual, no write) and the linear view-depth target of the
//  scene pass is bound as a plain texture (no read/write hazard — v1-audit P1-L8).
//
#include <metal_stdlib>
#include "SharedTypes.h"
using namespace metal;

inline float mr_hash_f(uint n) {
    n ^= n >> 16; n *= 0x7feb352du; n ^= n >> 15; n *= 0x846ca68bu; n ^= n >> 16;
    return float(n) * (1.0 / 4294967296.0);
}

inline bool mr_particle_solid(texture3d<uint, access::sample> voxels, int3 c) {
    if (c.x < 0 || c.y < 0 || c.z < 0 || c.x >= MR_WORLD_X || c.y >= MR_WORLD_Y || c.z >= MR_WORLD_Z) return false;
    uint mat = voxels.read(uint3(c)).r;
    return mat != uint(MR_MAT_AIR);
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
            p.positionLife = float4(em.originRadius.xyz + dir * em.originRadius.w * mr_hash_f(seed + 4u), life);
            p.velocityMax = float4(em.velocitySpread.xyz + dir * em.velocitySpread.w * mr_hash_f(seed + 5u), life);
            p.color = em.color;
            float size = mix(em.sizeLife.x, em.sizeLife.y, mr_hash_f(seed + 6u));
            float drag = (em.kind == 2u) ? 1.4 : 0.6;
            float buoy = (em.kind == 2u || em.kind == 3u) ? 4.0 : 0.0;
            p.params = float4(size, float(em.kind), drag, buoy);
        }
    }

    if (p.positionLife.w <= 0.0) {
        particles[id] = p;
        return;
    }

    float dt = sim.gravityDt.w;
    float3 vel = p.velocityMax.xyz;
    float3 pos = p.positionLife.xyz;
    float kind = p.params.y;
    vel += sim.gravityDt.xyz * dt * ((kind == 2.0 || kind == 3.0) ? 0.15 : 1.0);
    vel += sim.wind.xyz * dt * ((kind == 2.0) ? 1.0 : 0.15);
    vel.y += p.params.w * dt;
    vel *= exp(-p.params.z * dt);
    float3 newPos = pos + vel * dt;

    // Voxel collision with per-axis reflection (P2-R4: no more "climbing" walls)
    int3 oldCell = int3(floor(pos));
    int3 newCell = int3(floor(newPos));
    if (mr_particle_solid(voxels, newCell)) {
        if (newCell.x != oldCell.x && !mr_particle_solid(voxels, int3(oldCell.x, newCell.y, newCell.z))) { vel.x = -vel.x * 0.35; newPos.x = pos.x; }
        else if (newCell.z != oldCell.z && !mr_particle_solid(voxels, int3(newCell.x, newCell.y, oldCell.z))) { vel.z = -vel.z * 0.35; newPos.z = pos.z; }
        else { vel.y = fabs(vel.y) * 0.35; vel.xz *= 0.55; newPos.y = max(pos.y, float(newCell.y) + 1.02); }
        if (kind == 1.0) p.positionLife.w *= 0.5;
    }
    if (newPos.y < MR_WATER_Y) {
        newPos.y = MR_WATER_Y + 0.02;
        vel.y = fabs(vel.y) * 0.2;
        vel.xz *= 0.5;
        if (kind == 1.0 || kind == 3.0) p.positionLife.w = min(p.positionLife.w, 0.05);
    }

    p.positionLife.xyz = newPos;
    p.positionLife.w -= dt;
    p.velocityMax.xyz = vel;

    float life01 = saturate(p.positionLife.w / max(p.velocityMax.w, 1e-3));
    if (kind == 2.0) {
        p.color.w = life01 * life01 * 0.85;
        p.params.x += dt * 1.6;                 // smoke expands
    } else if (kind == 3.0) {
        p.color.xyz = mix(float3(1.0, 0.2, 0.02), float3(1.0, 0.85, 0.2), life01);
        p.color.w = life01;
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
    float glow = (in.kind == 1.0) ? 4.0 : ((in.kind == 3.0) ? 3.0 : 1.0);
    float coverage = (in.kind == 2.0) ? 1.0 : 0.35;
    // premultiplied alpha output (blend: one, oneMinusSourceAlpha)
    o.color = float4(in.color.xyz * glow * alpha, alpha * coverage);
    return o;
}
