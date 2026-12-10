// Helper passes for the HW GS renderer (gs_hw.cpp): textured blits between targets and solid fills (partial clears).
// Both draw one quad from the vertex id (triangle strip of 4) inside `rect` (NDC: left, top, right, bottom). The source
// since 2026-12-09 (hand-written MSL; before, gs_util.hlsl through glslang and SPIRV-Cross).
#include <metal_stdlib>
using namespace metal;

struct Quad // buffer(0)
{
    float4 rect;
    float4 uvRect;   // blit: source texture coordinates (0..1) at the left/top and right/bottom edges
    float4 color;    // fill: colour 0..1
    float4 params;   // x: fill depth 0..1, y: blit writes alpha 1 (the displayed picture)
};

struct QuadVaryings
{
    float2 uv [[user(locn0)]];
    float4 pos [[position]];
};

vertex QuadVaryings gs_quad_vs(uint id [[vertex_id]], constant Quad &q [[buffer(0)]])
{
    const float2 c = float2(float(id & 1u), float(id >> 1u));
    QuadVaryings o;
    o.pos = float4(mix(q.rect.x, q.rect.z, c.x), mix(q.rect.y, q.rect.w, c.y), 0.0, 1.0);
    o.uv = mix(q.uvRect.xy, q.uvRect.zw, c);
    return o;
}

fragment float4 gs_blit_ps(QuadVaryings i [[stage_in]], constant Quad &q [[buffer(0)]],
                           texture2d<float> source [[texture(0)]], sampler sourceSampler [[sampler(0)]])
{
    const float4 t = source.sample(sourceSampler, i.uv);
    return float4(t.xyz, (q.params.y > 0.5) ? 1.0 : t.w);
}

fragment float4 gs_fill_color_ps(QuadVaryings i [[stage_in]], constant Quad &q [[buffer(0)]])
{
    return q.color;
}

struct DepthOut
{
    float depth [[depth(any)]];
};

fragment DepthOut gs_fill_depth_ps(QuadVaryings i [[stage_in]], constant Quad &q [[buffer(0)]])
{
    DepthOut o;
    o.depth = q.params.x;
    return o;
}
