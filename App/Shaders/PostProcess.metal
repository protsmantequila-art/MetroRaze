#include <metal_stdlib>
#include "SharedTypes.h"
using namespace metal;

struct FSOut {
    float4 position [[position]];
    float2 uv;
};

vertex FSOut post_vs(uint vid [[vertex_id]]) {
    float2 pos = float2((vid << 1) & 2, vid & 2);
    FSOut o;
    o.position = float4(pos * 2.0 - 1.0, 0, 1);
    o.uv = float2(pos.x, 1.0 - pos.y);
    return o;
}

constexpr sampler linearClamp(address::clamp_to_edge, filter::linear);

// Bright-pass extract
fragment float4 bloom_threshold_fs(
    FSOut in [[stage_in]],
    texture2d<float> src [[texture(0)]],
    constant BloomUniforms &b [[buffer(MR_BUF_PARAMS)]])
{
    float3 c = src.sample(linearClamp, in.uv).xyz;
    float br = max(c.r, max(c.g, c.b));
    float soft = saturate((br - b.params.x + b.params.y) / max(2.0 * b.params.y, 1e-4));
    soft = soft * soft;
    float contrib = max(br - b.params.x, 0.0) / max(br, 1e-4);
    contrib = max(contrib, soft);
    return float4(c * contrib, 1.0);
}

fragment float4 bloom_downsample_fs(
    FSOut in [[stage_in]],
    texture2d<float> src [[texture(0)]],
    constant BloomUniforms &b [[buffer(MR_BUF_PARAMS)]])
{
    float2 t = b.texel.xy;
    float3 c = 0.0;
    c += src.sample(linearClamp, in.uv + float2(-t.x, -t.y)).xyz;
    c += src.sample(linearClamp, in.uv + float2( t.x, -t.y)).xyz;
    c += src.sample(linearClamp, in.uv + float2(-t.x,  t.y)).xyz;
    c += src.sample(linearClamp, in.uv + float2( t.x,  t.y)).xyz;
    c += src.sample(linearClamp, in.uv).xyz * 4.0;
    return float4(c / 8.0, 1.0);
}

fragment float4 bloom_upsample_fs(
    FSOut in [[stage_in]],
    texture2d<float> src [[texture(0)]],
    texture2d<float> low [[texture(1)]],
    constant BloomUniforms &b [[buffer(MR_BUF_PARAMS)]])
{
    float2 t = b.texel.zw * b.params.w;
    float3 blur = 0.0;
    blur += src.sample(linearClamp, in.uv + float2(-t.x, 0)).xyz * 0.25;
    blur += src.sample(linearClamp, in.uv + float2( t.x, 0)).xyz * 0.25;
    blur += src.sample(linearClamp, in.uv + float2(0, -t.y)).xyz * 0.25;
    blur += src.sample(linearClamp, in.uv + float2(0,  t.y)).xyz * 0.25;
    float3 base = low.sample(linearClamp, in.uv).xyz;
    return float4(base + blur * b.params.z, 1.0);
}

inline float3 mr_aces_filmic(float3 x) {
    const float a = 2.51, bb = 0.03, c = 2.43, d = 0.59, e = 0.14;
    return saturate((x * (a * x + bb)) / (x * (c * x + d) + e));
}

fragment float4 composite_fs(
    FSOut in [[stage_in]],
    texture2d<float> scene [[texture(0)]],
    texture2d<float> bloom [[texture(1)]],
    constant CompositeUniforms &c [[buffer(MR_BUF_PARAMS)]])
{
    float3 col = scene.sample(linearClamp, in.uv).xyz;
    float3 b = bloom.sample(linearClamp, in.uv).xyz;
    col += b * c.params.z;
    col *= c.params.x; // exposure
    // saturation / contrast
    float luma = dot(col, float3(0.2126, 0.7152, 0.0722));
    col = mix(float3(luma), col, c.grade.x);
    col = (col - 0.5) * c.grade.y + 0.5;
    col *= c.tint.xyz;
    col += c.grade.z; // flash
    col = mr_aces_filmic(col);
    // vignette
    float2 vc = in.uv * 2.0 - 1.0;
    float vig = saturate(1.0 - dot(vc, vc) * c.params.y);
    col *= vig;
    col *= (1.0 - c.grade.w * length(vc)); // damage vignette
    // film grain
    float grain = fract(sin(dot(in.uv * c.params.w, float2(12.9898, 78.233))) * 43758.5453);
    col += (grain - 0.5) * c.tint.w;
    return float4(col, 1.0);
}

// Bilinear upscale fallback when MetalFX is unavailable.
fragment float4 upsample_fallback_fs(
    FSOut in [[stage_in]],
    texture2d<float> src [[texture(0)]])
{
    return src.sample(linearClamp, in.uv);
}
