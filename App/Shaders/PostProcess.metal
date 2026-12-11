//
//  PostProcess.metal — bloom (half-res threshold, ping-pong down, additive up),
//  auto-exposure luminance reduction and the final ACES composite.
//
#include <metal_stdlib>
#include "SharedTypes.h"
using namespace metal;

struct FSOut {
    float4 position [[position]];
    float2 uv;
};

vertex FSOut post_vs(uint vid [[vertex_id]]) {
    float2 pos = float2(float((vid << 1) & 2u), float(vid & 2u));
    FSOut o;
    o.position = float4(pos * 2.0 - 1.0, 0.0, 1.0);
    o.uv = float2(pos.x, 1.0 - pos.y);
    return o;
}

constexpr sampler linearClamp(address::clamp_to_edge, filter::linear);

// Bright-pass extract, rendered into the HALF-resolution first bloom level.
// 4 bilinear taps (= 16 texel box) to avoid fireflies from single sparks.
fragment float4 bloom_threshold_fs(
    FSOut in [[stage_in]],
    texture2d<float, access::sample> src [[texture(0)]],
    constant BloomUniforms &b [[buffer(MR_BUF_PARAMS)]])
{
    float2 t = b.texel.xy;   // source texel size
    float3 c = float3(0.0);
    c += src.sample(linearClamp, in.uv + float2(-t.x, -t.y) * 0.5).xyz;
    c += src.sample(linearClamp, in.uv + float2( t.x, -t.y) * 0.5).xyz;
    c += src.sample(linearClamp, in.uv + float2(-t.x,  t.y) * 0.5).xyz;
    c += src.sample(linearClamp, in.uv + float2( t.x,  t.y) * 0.5).xyz;
    c *= 0.25;
    c = min(c, float3(64.0));
    float br = max(c.r, max(c.g, c.b));
    float knee = max(b.params.y, 1e-4);
    float soft = clamp(br - b.params.x + knee, 0.0, 2.0 * knee);
    soft = soft * soft / (4.0 * knee);
    float contrib = max(soft, br - b.params.x) / max(br, 1e-4);
    return float4(c * contrib, 1.0);
}

// 13-tap-lite (5 taps) downsample: src level n -> level n+1.
fragment float4 bloom_downsample_fs(
    FSOut in [[stage_in]],
    texture2d<float, access::sample> src [[texture(0)]],
    constant BloomUniforms &b [[buffer(MR_BUF_PARAMS)]])
{
    float2 t = b.texel.xy;
    float3 c = float3(0.0);
    c += src.sample(linearClamp, in.uv + float2(-t.x, -t.y)).xyz;
    c += src.sample(linearClamp, in.uv + float2( t.x, -t.y)).xyz;
    c += src.sample(linearClamp, in.uv + float2(-t.x,  t.y)).xyz;
    c += src.sample(linearClamp, in.uv + float2( t.x,  t.y)).xyz;
    c += src.sample(linearClamp, in.uv).xyz * 4.0;
    return float4(c * 0.125, 1.0);
}

// Tent upsample of the smaller level; the PSO blends additively (one, one) into the larger
// level, so the destination is never sampled in the same pass (v1-audit P0-R4).
fragment float4 bloom_upsample_fs(
    FSOut in [[stage_in]],
    texture2d<float, access::sample> src [[texture(0)]],
    constant BloomUniforms &b [[buffer(MR_BUF_PARAMS)]])
{
    float2 t = b.texel.xy * b.params.w;
    float3 c = float3(0.0);
    c += src.sample(linearClamp, in.uv + float2(-t.x, -t.y)).xyz;
    c += src.sample(linearClamp, in.uv + float2( 0.0, -t.y)).xyz * 2.0;
    c += src.sample(linearClamp, in.uv + float2( t.x, -t.y)).xyz;
    c += src.sample(linearClamp, in.uv + float2(-t.x,  0.0)).xyz * 2.0;
    c += src.sample(linearClamp, in.uv).xyz * 4.0;
    c += src.sample(linearClamp, in.uv + float2( t.x,  0.0)).xyz * 2.0;
    c += src.sample(linearClamp, in.uv + float2(-t.x,  t.y)).xyz;
    c += src.sample(linearClamp, in.uv + float2( 0.0,  t.y)).xyz * 2.0;
    c += src.sample(linearClamp, in.uv + float2( t.x,  t.y)).xyz;
    return float4(c * (1.0 / 16.0) * b.params.z, 1.0);
}

// Auto exposure: one threadgroup of 256 threads, 32x32 sample grid, log-average luminance.
kernel void luminance_reduce(
    texture2d<float, access::sample> scene [[texture(0)]],
    device float *lumaOut [[buffer(MR_BUF_LUMA)]],
    uint tid [[thread_index_in_threadgroup]])
{
    threadgroup float partial[256];
    float acc = 0.0;
    for (uint k = 0u; k < 4u; ++k) {
        uint idx = tid * 4u + k;           // 0..1023
        float2 uv = (float2(float(idx % 32u), float(idx / 32u)) + 0.5) / 32.0;
        float3 c = scene.sample(linearClamp, uv).xyz;
        float l = dot(c, float3(0.2126, 0.7152, 0.0722));
        acc += log(max(l, 1e-4));
    }
    partial[tid] = acc;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint stride = 128u; stride > 0u; stride >>= 1) {
        if (tid < stride) partial[tid] += partial[tid + stride];
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (tid == 0u) {
        lumaOut[0] = exp(partial[0] / 1024.0);
    }
}

inline float3 mr_aces_filmic(float3 x) {
    const float a = 2.51;
    const float bb = 0.03;
    const float c = 2.43;
    const float d = 0.59;
    const float e = 0.14;
    return saturate((x * (a * x + bb)) / (x * (c * x + d) + e));
}

fragment float4 composite_fs(
    FSOut in [[stage_in]],
    texture2d<float, access::sample> scene [[texture(0)]],
    texture2d<float, access::sample> bloom [[texture(1)]],
    constant CompositeUniforms &c [[buffer(MR_BUF_PARAMS)]])
{
    float3 col = scene.sample(linearClamp, in.uv).xyz;
    float3 bl = bloom.sample(linearClamp, in.uv).xyz;
    col += bl * c.params.z;
    col *= c.params.x;                    // exposure (auto-exposure adapted on CPU)
    col *= 1.0 + c.grade.z;               // explosion flash: multiplicative (P1-L11)
    float luma = dot(col, float3(0.2126, 0.7152, 0.0722));
    col = mix(float3(luma), col, c.grade.x);
    col *= c.tint.xyz;
    col = mr_aces_filmic(max(col, float3(0.0)));
    // contrast in display γ2.2 domain, pivot 0.5, then back to linear for sRGB drawable (P0-R5)
    float3 pc = pow(max(col, float3(0.0)), float3(1.0 / 2.2));
    pc = saturate((pc - 0.5) * c.grade.y + 0.5);
    col = pow(pc, float3(2.2));
    float2 vc = in.uv * 2.0 - 1.0;
    float vig = 1.0 - c.params.y * smoothstep(0.5, 1.45, length(vc));
    col *= vig;
    col *= 1.0 - c.grade.w * saturate(length(vc) - 0.3);   // damage vignette
    float grain = fract(sin(dot(in.uv * (c.params.w + 1.0), float2(12.9898, 78.233))) * 43758.5453);
    col += (grain - 0.5) * c.tint.w;
    return float4(saturate(col), 1.0);
}

// Bilinear upscale fallback when MetalFX is unavailable.
fragment float4 upsample_fallback_fs(
    FSOut in [[stage_in]],
    texture2d<float, access::sample> src [[texture(0)]])
{
    return src.sample(linearClamp, in.uv);
}
