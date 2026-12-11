#include <metal_stdlib>
#include "SharedTypes.h"
using namespace metal;

inline float mr_hash_f(uint n) {
    n ^= n >> 16; n *= 0x7feb352du; n ^= n >> 15; n *= 0x846ca68bu; n ^= n >> 16;
    return float(n) * (1.0 / 4294967296.0);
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

    // Spawn from emitters that claim this index range.
    for (uint e = 0; e < sim.emitterCount; ++e) {
        EmitterGPU em = emitters[e];
        if (em.count == 0u) continue;
        uint end = em.start + em.count;
        if (id >= em.start && id < end) {
            uint seed = em.seed ^ (id * 747796405u) ^ sim.frameIndex;
            float3 rnd = float3(mr_hash_f(seed), mr_hash_f(seed + 1u), mr_hash_f(seed + 2u));
            float3 dir = normalize(rnd * 2.0 - 1.0);
            float life = mix(em.sizeLife.z, em.sizeLife.w, mr_hash_f(seed + 3u));
            p.positionLife = float4(em.originRadius.xyz + dir * em.originRadius.w * mr_hash_f(seed + 4u), life);
            p.velocityMax = float4(em.velocitySpread.xyz + dir * em.velocitySpread.w * mr_hash_f(seed + 5u), life);
            p.color = em.color;
            float size = mix(em.sizeLife.x, em.sizeLife.y, mr_hash_f(seed + 6u));
            float drag = (em.kind == 2u) ? 1.4 : 0.6; // smoke vs debris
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
    vel += sim.gravityDt.xyz * dt;
    vel += sim.wind.xyz * dt * ((kind == 2.0) ? 1.0 : 0.15);
    vel.y += p.params.w * dt;
    vel *= exp(-p.params.z * dt);
    pos += vel * dt;

    // Ground / voxel collision (sample foot)
    int3 cell = int3(floor(pos));
    if (cell.x >= 0 && cell.y >= 0 && cell.z >= 0 &&
        cell.x < MR_WORLD_X && cell.y < MR_WORLD_Y && cell.z < MR_WORLD_Z) {
        uint mat = voxels.read(uint3(cell)).r;
        if (mat != MR_MAT_AIR && mat != MR_MAT_WATER) {
            pos.y = float(cell.y) + 1.05;
            vel.y = fabs(vel.y) * 0.35;
            vel.xz *= 0.55;
            if (kind == 1.0) p.positionLife.w *= 0.5; // sparks die on hit
        }
    }
    if (pos.y < 0.0) {
        pos.y = 0.05;
        vel.y = fabs(vel.y) * 0.4;
        vel.xz *= 0.6;
    }

    p.positionLife.xyz = pos;
    p.positionLife.w -= dt;
    p.velocityMax.xyz = vel;

    // Fade
    float life01 = saturate(p.positionLife.w / max(p.velocityMax.w, 1e-3));
    if (kind == 2.0) {
        p.color.w = life01 * life01;
        p.params.x *= 1.0 + (1.0 - life01) * 1.8; // smoke expands
    } else if (kind == 3.0) {
        p.color.xyz = mix(float3(1.0, 0.2, 0.02), float3(1.0, 0.85, 0.2), life01);
        p.color.w = life01;
    } else {
        p.color.w = life01;
    }
    particles[id] = p;
}

struct ParticleVSIn {
    float2 corner;
};

struct ParticleVSOut {
    float4 position [[position]];
    float4 color;
    float2 uv;
    float pointSize [[point_size]];
};

vertex ParticleVSOut particle_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant ParticleGPU *particles [[buffer(MR_BUF_PARTICLES)]],
    constant FrameUniforms &u [[buffer(MR_BUF_FRAME)]])
{
    ParticleGPU p = particles[iid];
    ParticleVSOut o;
    if (p.positionLife.w <= 0.0) {
        o.position = float4(0, 0, -2, 1);
        o.color = float4(0);
        o.uv = float2(0);
        o.pointSize = 0.0;
        return o;
    }
    // Billboard via point sprites for density
    float4 clip = u.viewProj * float4(p.positionLife.xyz, 1.0);
    o.position = clip;
    o.color = p.color;
    o.uv = float2(0.5);
    float dist = max(clip.w, 0.1);
    o.pointSize = clamp((p.params.x * 180.0) / dist, 1.0, 48.0);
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
    // Soft depth compare
    float2 uv = in.position.xy * u.resolution.zw;
    constexpr sampler s(address::clamp_to_edge, filter::linear);
    float sceneZ = sceneDepth.sample(s, uv).r;
    float particleZ = 1.0 / max(in.position.w, 1e-5); // view-space depth from 1/clip.w
    float soft = saturate((sceneZ - particleZ) * 0.15 + 0.5);
    o.color = float4(in.color.xyz, alpha * soft);
    return o;
}
