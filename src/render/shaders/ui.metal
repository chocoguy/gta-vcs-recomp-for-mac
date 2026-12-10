// Dear ImGui's draw lists through the RHI (render/ui_renderer.cpp). The source since 2026-12-09 (hand-written MSL;
// before, ui.hlsl through glslang and SPIRV-Cross).
#include <metal_stdlib>
using namespace metal;

struct Ui // buffer(0)
{
    float4 scaleOffset; // ImGui display coordinates -> NDC: xy scale, zw offset
};

struct UiIn
{
    float2 pos [[attribute(0)]];
    float2 uv [[attribute(1)]];
    float4 col [[attribute(2)]];
};

struct UiVaryings
{
    float4 col [[user(locn0)]];
    float2 uv [[user(locn1)]];
    float4 pos [[position]];
};

vertex UiVaryings ui_vs(UiIn i [[stage_in]], constant Ui &u [[buffer(0)]])
{
    UiVaryings o;
    o.pos = float4((i.pos * u.scaleOffset.xy) + u.scaleOffset.zw, 0.0, 1.0);
    o.col = i.col;
    o.uv = i.uv;
    return o;
}

fragment float4 ui_ps(UiVaryings i [[stage_in]], texture2d<float> uiTexture [[texture(0)]], sampler uiSampler [[sampler(0)]])
{
    return i.col * uiTexture.sample(uiSampler, i.uv);
}
