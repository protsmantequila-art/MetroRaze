#include <metal_stdlib>
#include "SharedTypes.h"
using namespace metal;

struct EntityIn {
    float4 position [[attribute(0)]];
    float4 normal   [[attribute(1)]];
};

struct EntityOut {
    float4 position [[position]];
    float3 worldPos;
    float3 normal;
    float4 color;
    float4 material;
    float viewDepth;
};

vertex EntityOut entity_vs(
    EntityIn in [[stage_in]],
    constant FrameUniforms &u [[buffer(MR_BUF_FRAME)]],
    constant EntityInstanceGPU *entities [[buffer(MR_BUF_ENTITIES)]],
    uint iid [[instance_id]])
{
    EntityInstanceGPU e = entities[iid];
    float4 world = e.model * float4(in.position.xyz, 1.0);
    float3 n = normalize((e.model * float4(in.normal.xyz, 0.0)).xyz);
    EntityOut o;
    o.position = u.viewProj * world;
    o.worldPos = world.xyz;
    o.normal = n;
    o.color = e.color;
    o.material = e.material;
    o.viewDepth = o.position.w;
    return o;
}

struct EntityFSOut {
    float4 color [[color(0)]];
    float depth [[color(1)]];
};

fragment EntityFSOut entity_fs(
    EntityOut in [[stage_in]],
    constant FrameUniforms &u [[buffer(MR_BUF_FRAME)]])
{
    EntityFSOut o;
    float3 N = normalize(in.normal);
    float3 L = normalize(u.sunDir.xyz);
    float ndl = saturate(dot(N, L));
    float3 albedo = in.color.xyz;
    float3 lit = albedo * (u.skyHorizon.xyz * u.skyHorizon.w + u.sunColor.xyz * u.sunDir.w * ndl);
    lit += albedo * in.color.w; // emissive boost
    float metallic = in.material.x;
    float roughness = max(in.material.y, 0.04);
    float3 V = normalize(u.cameraPos.xyz - in.worldPos);
    float3 H = normalize(L + V);
    float spec = pow(saturate(dot(N, H)), mix(16.0, 128.0, 1.0 - roughness));
    lit += mix(float3(0.04), albedo, metallic) * spec * u.sunColor.xyz;
    o.color = float4(lit, 1.0);
    o.depth = in.viewDepth;
    return o;
}

#if __METAL_VERSION__ >= 300
// Hardware ray tracing intersection entry — only compiled for Metal 3.
#include <metal_raytracing>

using raytracing::intersector;
using raytracing::intersection_type;
using raytracing::primitive_acceleration_structure;
using raytracing::instance_acceleration_structure;

struct RTPayload {
    float3 color;
    float t;
    bool hit;
};

kernel void rt_reflection_probe(
    texture2d<float, access::write> outColor [[texture(0)]],
    constant FrameUniforms &u [[buffer(MR_BUF_FRAME)]],
    instance_acceleration_structure accel [[buffer(MR_BUF_ACCEL)]],
    uint2 gid [[thread_position_in_grid]])
{
    // Optional debug / hybrid probe path. Main reflections are handled in voxel_fs;
    // this kernel is linked so the RT pipeline state validates on M5/A17+.
    if (gid.x >= uint(u.resolution.x) || gid.y >= uint(u.resolution.y)) return;
    if ((u.flags & MR_FLAG_HARDWARE_RT) == 0u) {
        return;
    }
    float2 uv = (float2(gid) + 0.5) * u.resolution.zw;
    float2 ndc = float2(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
    float4 nearH = u.invViewProj * float4(ndc, 0.0, 1.0);
    float4 farH  = u.invViewProj * float4(ndc, 1.0, 1.0);
    float3 origin = nearH.xyz / max(nearH.w, 1e-5);
    float3 dir = normalize(farH.xyz / max(farH.w, 1e-5) - origin);

    raytracing::ray r;
    r.origin = origin;
    r.direction = dir;
    r.min_distance = 0.05;
    r.max_distance = 400.0;

    intersector<triangle_data, instancing> inter;
    inter.assume_geometry_type(raytracing::geometry_type::triangle);
    auto hit = inter.intersect(r, accel);
    if (hit.type == intersection_type::triangle) {
        // Write a subtle marker; shading combines with voxel path on CPU flags.
        outColor.write(float4(0.8, 0.85, 1.0, 1.0), gid);
    }
}
#endif
