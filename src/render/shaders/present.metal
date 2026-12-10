// The game's picture letterboxed into the window: one quad from the vertex id (triangle strip of 4). The source since
// 2026-12-09 (hand-written MSL; before, present.hlsl through glslang and SPIRV-Cross).
#include <metal_stdlib>
using namespace metal;

struct Params // buffer(0)
{
    float4 rect;  // NDC: left, top, right, bottom
    float2 uvMax; // the used part of the texture
    float2 pad;
};

struct PresentVaryings
{
    float2 uv [[user(locn0)]];
    float4 pos [[position]];
};

vertex PresentVaryings present_vs(uint id [[vertex_id]], constant Params &p [[buffer(0)]])
{
    const float2 c = float2(float(id & 1u), float(id >> 1u));
    PresentVaryings o;
    o.pos = float4(mix(p.rect.x, p.rect.z, c.x), mix(p.rect.y, p.rect.w, c.y), 0.0, 1.0);
    o.uv = c * p.uvMax;
    return o;
}

fragment float4 present_ps(PresentVaryings i [[stage_in]], texture2d<float> picture [[texture(0)]],
                           sampler pictureSampler [[sampler(0)]])
{
    return picture.sample(pictureSampler, i.uv);
}
