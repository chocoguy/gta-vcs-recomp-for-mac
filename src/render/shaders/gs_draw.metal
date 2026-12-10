// GS primitive drawing for the HW GS renderer (gs_hw.cpp). The source since 2026-12-09 (hand-written MSL; before, the
// HLSL gs_draw.hlsl through glslang and SPIRV-Cross - the same expressions in the same order, so the same pixels:
// docs/NATIVE_RENDERER.md "Shaders"). Compiled by the Metal device at run time with fast math off.
// Render targets hold PS2 rows top-down (texture row = PS2 row); colours and alpha are 0..255 values / 255.
//
// The pixel shader gs_draw_ps is specialised by function constants (rhi::ShaderCode::constants) where it used to be 28
// files built with defines:
//   0 kSampleMode: one way of reading the texture, picked per draw by gs_hw.cpp (drawSampleMode): only that path's code,
//     so fewer registers and no branches between paths (docs/PERFORMANCE.md 18). The same code as the per-draw choice of
//     mode 0, so the same pixels.
//       0 every way, chosen per draw from the constants (PS2X_HW_SPECIALISE=0; PS2X_HW_GATHER=verify)
//       1 no texture   2 nearest (fetchTexel)   3 the GS's bilinear by four loads   4 the hardware sampler (anisotropic)
//       5 the GS's bilinear by gather   6 a render target read 1:1 at full resolution (sampleRtFull)
//   1 kDualSource: the blend factor C as the second colour too (Source1Alpha blending)
//   2 kShaderDepth: the pixel shader writes the GS depth; 0: the rasterised depth (the same value, both the vertex depth
//     interpolated linearly in screen space) with early depth rejection on (docs/PERFORMANCE.md 26)
#include <metal_stdlib>
using namespace metal;

constant int kSampleMode [[function_constant(0)]];
constant int kDualSource [[function_constant(1)]];
constant int kShaderDepth [[function_constant(2)]];
constant bool kDual = kDualSource != 0;
constant bool kDepth = kShaderDepth != 0;

struct Draw // buffer(0)
{
    float4 targetRtFix;    // target size (PS2 pixels), render-target texel scale x (y: rtOrigin.w), FIX
    int4 tmeTfxTccFst;
    int4 linearIipFgeAte;
    int4 atstArefAfailRt;  // ATST, AREF, pass (0: alpha-test passing pixels, 1: failing ones), texture is a render target
    int4 texSizeWrap;      // texture w, h, WMS, WMT
    int4 region;           // MINU, MAXU, MINV, MAXV
    float4 rtOrigin;       // xy: texture origin inside the render target (PS2 pixels); z: pixel-centre offset (0.5: the
                           // GS samples pixel X at X, Metal at X + 0.5 - geometry moves by z to sample where the GS does);
                           // w: render-target texel scale y
    int4 blendCPremul;     // C (0 As, 1 Ad, 2 FIX), premultiply (0 none, 1 rgb *= C, 2 rgb *= 1 + C)
    float4 fogColor;       // rgb 0..255
    float4 filterSize;     // a filtered read (atstArefAfailRt.w == 3, sampleRtFiltered): xy the footprint of one target
                           // PS2 pixel in source texels (the tent's half-width), zw the source's size in texels (clamp)
    float4 filterDest;     // a filtered read: xy the target's own scale (target pixels per PS2 pixel)
};

// Native draws (packet-level HLE, docs/NATIVE_RENDERER.md stage 4+): the VU1 work on the GPU. One constant block for
// every kind; nat[31] = GS XYOFFSET in pixels (xy), Z format scale (z), filled by the renderer. buffer(1)
// VcsWorld: 0-3 GS window matrix rows (scale / offset folded in, VU data 28-31, 42, 43), 4-6 texture matrix rows * 1/255
//   (44-46), 7-9 prelit colour scale / offset / clamp (0x9c-0x9e), 10 fog (x on, y bias, z scale per w; 53),
//   11-14 clip-test matrix rows, folded (24-27)
// VcsLit: 0-3 GS window matrix (28-31), 4-6 texture matrix * 1/255, 7 fog, 8-11 clip-test matrix (24-27),
//   12-14 light direction rows (lanes = lights), 15-18 light colours * material, 19 ambient * material, 20 clamp,
//   21.x material alpha
struct Native
{
    float4 nat[32];
};

// The vertex stage's output. Points need a size (the vertex stage's output only: a pixel shader input the vertex shader
// doesn't write fails the pipeline); the clip distances are the PS2 clip test's near / far planes on native draws.
struct DrawVaryings
{
    float3 stq [[user(locn0)]];
    float4 col [[user(locn1)]];
    float4 colFlat [[user(locn2)]]; // the recorder gives flat primitives one colour on every vertex
    float fog [[user(locn3)]];      // 0..1 (1 = no fog)
    float depth [[user(locn4)]];
    float4 pos [[position]];
    float psize [[point_size]];
    float clip [[clip_distance]][2];
};

struct DrawIn
{
    float3 stq [[user(locn0), center_no_perspective]];
    float4 col [[user(locn1), center_no_perspective]];
    float4 colFlat [[user(locn2), flat]];
    float fog [[user(locn3), center_no_perspective]];
    float depth [[user(locn4), center_no_perspective]];
    float4 pos [[position]];
};

struct VSIn
{
    float3 pos [[attribute(0)]]; // PS2 pixels; depth 0..1
    float3 stq [[attribute(1)]]; // STQ, or U/V texels with q = 1 (FST)
    float4 col [[attribute(2)]];
    float fog [[attribute(3)]];  // 0..1 (1 = no fog)
};

vertex DrawVaryings gs_draw_vs(VSIn i [[stage_in]], constant Draw &d [[buffer(0)]])
{
    DrawVaryings o;
    const float2 p = (i.pos.xy + float2(d.rtOrigin.z)) / d.targetRtFix.xy;
    o.pos = float4((p.x * 2.0) - 1.0, 1.0 - (p.y * 2.0), i.pos.z, 1.0);
    o.depth = i.pos.z;
    o.stq = i.stq;
    o.col = i.col;
    o.colFlat = i.col;
    o.fog = i.fog;
    o.clip[0] = 1.0;
    o.clip[1] = 1.0;
    o.psize = 1.0;
    return o;
}

// XYZF2 / STQ / clip planes from the GS window position S and the clip-test position C (shared by the native kinds)
static void nativePosition(float4 S, float4 C, float3 st, thread DrawVaryings &o, constant Draw &d, constant Native &n)
{
    const float q = 1.0 / S.w;
    const float3 s = S.xyz * q;
    // XYZF2 from FTOI4: X / Y in 12.4 fixed point, Z the integer part
    const float2 xy = (trunc(s.xy * 16.0) / float2(16.0)) - n.nat[31].xy;
    const float z = floor(trunc(s.z * 16.0) / 16.0);
    const float depth = fast::min(z * n.nat[31].z, 1.0);
    const float2 p = (xy + float2(d.rtOrigin.z)) / d.targetRtFix.xy;
    o.pos = float4(((p.x * 2.0) - 1.0) * S.w, (1.0 - (p.y * 2.0)) * S.w, depth * S.w, S.w);
    o.depth = depth;
    o.clip[0] = C.z + C.w;
    o.clip[1] = C.w - C.z;
    o.stq = st * q;
    o.psize = 1.0;
}

static float nativeFog(float4 fog, float w)
{
    float f = 0.0;
    if (fog.x > 0.5)
        f = fast::clamp((fog.z * w) + fog.y, 0.0, 255.0);
    return floor(trunc(f * 16.0) / 16.0) / 255.0;
}

struct WorldIn
{
    float3 pos [[attribute(0)]]; // VU ITOF0 of the unpacked V3-16 position
    float3 uv [[attribute(1)]];  // ITOF0 of the V2-8 texture coordinate qword (x, y, z lanes)
    uint col [[attribute(2)]];   // the V4-5 colour's expanded bytes
};

// VCS prelit world (VU1 0x0030 with stages 0x0da / 0x4e0 / 0x2b6): see docs/game-internals.md
vertex DrawVaryings gs_world_vs(WorldIn i [[stage_in]], constant Draw &d [[buffer(0)]], constant Native &n [[buffer(1)]])
{
    DrawVaryings o = {};
    const float4 S = (((n.nat[0] * i.pos.x) + (n.nat[1] * i.pos.y)) + (n.nat[2] * i.pos.z)) + n.nat[3];
    const float4 C = (((n.nat[11] * i.pos.x) + (n.nat[12] * i.pos.y)) + (n.nat[13] * i.pos.z)) + n.nat[14];
    nativePosition(S, C, ((n.nat[4].xyz * i.uv.x) + (n.nat[5].xyz * i.uv.y)) + (n.nat[6].xyz * i.uv.z), o, d, n);
    const float4 c = float4(float(i.col & 255u), float((i.col >> 8u) & 255u), float((i.col >> 16u) & 255u), float(i.col >> 24u));
    o.col = trunc(fast::min(n.nat[8] + (n.nat[7] * c), n.nat[9])) / float4(255.0);
    o.colFlat = o.col;
    o.fog = nativeFog(n.nat[10], S.w);
    return o;
}

struct LitIn
{
    float3 pos [[attribute(0)]]; // skinned position (the VU's stage 0x5a5 output)
    float3 uv [[attribute(1)]];  // ITOF0 of the V2-8 texture coordinate qword
    float3 nrm [[attribute(2)]]; // skinned normal
};

// VCS lit / skinned models (VU1 0x0030 with stages 0x5a5 / 0x0da / 0x4ff / 0x2b6): see docs/game-internals.md
vertex DrawVaryings gs_lit_vs(LitIn i [[stage_in]], constant Draw &d [[buffer(0)]], constant Native &n [[buffer(1)]])
{
    DrawVaryings o = {};
    const float4 S = (((n.nat[0] * i.pos.x) + (n.nat[1] * i.pos.y)) + (n.nat[2] * i.pos.z)) + n.nat[3];
    const float4 C = (((n.nat[8] * i.pos.x) + (n.nat[9] * i.pos.y)) + (n.nat[10] * i.pos.z)) + n.nat[11];
    nativePosition(S, C, ((n.nat[4].xyz * i.uv.x) + (n.nat[5].xyz * i.uv.y)) + (n.nat[6].xyz * i.uv.z), o, d, n);
    const float4 l = fast::max(((n.nat[12] * i.nrm.x) + (n.nat[13] * i.nrm.y)) + (n.nat[14] * i.nrm.z), float4(0.0));
    const float4 c = trunc(fast::min(n.nat[20], ((((n.nat[15] * l.x) + (n.nat[16] * l.y)) + (n.nat[17] * l.z)) + (n.nat[18] * l.w)) + n.nat[19]));
    o.col = float4(c.xyz, n.nat[21].x) / float4(255.0);
    o.colFlat = o.col;
    o.fog = nativeFog(n.nat[7], S.w);
    return o;
}

// ---- the pixel shader ----------------------------------------------------------------------------------------------

// a signed modulo with the divisor's sign (SPIR-V's OpSMod, what the HLSL's % became)
static int smod(int x, int y)
{
    const int remainder = x - y * (x / y);
    return select(remainder + y, remainder, remainder == 0 || (x >= 0) == (y >= 0));
}

static int wrapc(int c, int size, int mode, int mn, int mx)
{
    int r = (c & mn) | mx;                       // REGION_REPEAT
    // REPEAT. GS sizes are powers of two: a mask, the same result as the modulo for every c; native effect buffers need
    // not be (the modulo is two integer divisions per coordinate and tap: docs/PERFORMANCE.md section 15)
    if (mode == 0)
    {
        if ((size & (size - 1)) == 0)
            r = c & (size - 1);
        else
            r = smod(smod(c, size) + size, size);
    }
    else if (mode == 1)
        r = clamp(c, 0, size - 1);               // CLAMP
    else if (mode == 2)
        r = clamp(c, mn, mx);                    // REGION_CLAMP
    return r;
}

struct Pixel
{
    constant Draw *d;
    texture2d<float> tex;
    sampler hwSampler; // anisotropic filtering (linearIipFgeAte.x == 2); the gather path's wrapping (3)
    float2 position;   // of the pixel being shaded (sampleRtFiltered)
    bool gatherMismatch = false; // PS2X_HW_GATHER=verify (mode 4 of the full shader)

    // the render target read: its pixels per PS2 pixel (x, y)
    float2 rtScale2() const { return float2(d->targetRtFix.z, d->rtOrigin.w); }

    float4 fetchTexel(int2 t) const
    {
        t.x = wrapc(t.x, d->texSizeWrap.x, d->texSizeWrap.z, d->region.x, d->region.y);
        t.y = wrapc(t.y, d->texSizeWrap.y, d->texSizeWrap.w, d->region.z, d->region.w);
        int2 at = t;
        if (d->atstArefAfailRt.w == 1)
            at = int2((float2(t) + d->rtOrigin.xy + float2(0.5)) * rtScale2());
        return tex.read(uint2(at), 0) * 255.0;
    }

    // A render target read 1:1 (a copy of the picture, texture texel = target pixel; atstArefAfailRt.w == 2): sampled at
    // the target's own resolution instead of once per PS2 texel, so a copy keeps the internal resolution. The wrap /
    // clamp still works on PS2 texels (a clamped coordinate takes the nearest sample inside the allowed texel). At scale 1
    // this fetches the same texels as fetchTexel.
    float4 fetchRtFull(int2 c) const
    {
        const float2 s = rtScale2();
        const int2 t = int2(floor(((float2(c) + float2(0.5)) / s) - d->rtOrigin.xy));
        int2 w;
        w.x = wrapc(t.x, d->texSizeWrap.x, d->texSizeWrap.z, d->region.x, d->region.y);
        w.y = wrapc(t.y, d->texSizeWrap.y, d->texSizeWrap.w, d->region.z, d->region.w);
        // the target pixels of texel w (non-integer scales: the native frame)
        const int2 lo = int2(ceil(((float2(w) + d->rtOrigin.xy) * s) - float2(0.5)));
        const int2 hi = int2(ceil((((float2(w) + d->rtOrigin.xy) + float2(1.0)) * s) - float2(0.5))) - int2(1);
        const int2 at = clamp(c, lo, max(lo, hi));
        return tex.read(uint2(at), 0) * 255.0;
    }

    float4 sampleRtFull(float2 uv) const
    {
        const float2 h = (uv + d->rtOrigin.xy) * rtScale2(); // target texels
        if (d->linearIipFgeAte.x == 0)
            return fetchRtFull(int2(floor(h)));
        const float2 p = h - float2(0.5);
        const int2 i = int2(floor(p));
        const float2 f = p - float2(i);
        const float4 c00 = fetchRtFull(i), c10 = fetchRtFull(i + int2(1, 0));
        const float4 c01 = fetchRtFull(i + int2(0, 1)), c11 = fetchRtFull(i + int2(1, 1));
        return mix(mix(c00, c10, float4(f.x)), mix(c01, c11, float4(f.x)), float4(f.y));
    }

    // The GS's bilinear (its texels, its weights) with the 2x2 texels fetched by gather (linearIipFgeAte.x 3 / 4): a
    // power-of-two texture with plain REPEAT / CLAMP wrapping, bound with a nearest sampler of the same wrapping
    // (gs_hw.cpp m_gatherSampler). The top-left texel is wrapped / clamped here, so the gather point is a texel corner
    // inside the texture, where the hardware's footprint is exact; the right / bottom neighbour wraps or clamps in the
    // sampler. The same values as fetchTexel's four loads, without their per-tap wrap arithmetic.
    float4 sampleGather(float2 uv)
    {
        const float2 p = uv - float2(0.5);
        const int2 i = int2(floor(p));
        const float2 f = p - floor(p);
        const int2 size = d->texSizeWrap.xy;
        int2 w;
        w.x = d->texSizeWrap.z == 0 ? (i.x & (size.x - 1)) : clamp(i.x, -1, size.x - 1);
        w.y = d->texSizeWrap.w == 0 ? (i.y & (size.y - 1)) : clamp(i.y, -1, size.y - 1);
        const float2 at = (float2(w) + float2(1.0)) / float2(size);
        // gather order: x (u0, v1), y (u1, v1), z (u1, v0), w (u0, v0)
        const float4 gr = tex.gather(hwSampler, at, int2(0), component::x);
        const float4 gg = tex.gather(hwSampler, at, int2(0), component::y);
        const float4 gb = tex.gather(hwSampler, at, int2(0), component::z);
        const float4 ga = tex.gather(hwSampler, at, int2(0), component::w);
        const float4 c00 = float4(gr.w, gg.w, gb.w, ga.w) * 255.0, c10 = float4(gr.z, gg.z, gb.z, ga.z) * 255.0;
        const float4 c01 = float4(gr.x, gg.x, gb.x, ga.x) * 255.0, c11 = float4(gr.y, gg.y, gb.y, ga.y) * 255.0;
        // mode 4 (PS2X_HW_GATHER=verify, the full shader): the four loads as well; a texel that differs paints magenta
        if (kSampleMode == 0 && d->linearIipFgeAte.x == 4)
            gatherMismatch = any(c00 != fetchTexel(i)) || any(c10 != fetchTexel(i + int2(1, 0))) ||
                             any(c01 != fetchTexel(i + int2(0, 1))) || any(c11 != fetchTexel(i + int2(1, 1)));
        return mix(mix(c00, c10, float4(f.x)), mix(c01, c11, float4(f.x)), float4(f.y));
    }

    // the GS's bilinear by four loads (the wrap worked out per tap: region modes, render targets read per PS2 texel)
    float4 sampleBilinear(float2 uv) const
    {
        const float2 p = uv - float2(0.5);
        const int2 i = int2(floor(p));
        const float2 f = p - float2(i);
        const float4 c00 = fetchTexel(i), c10 = fetchTexel(i + int2(1, 0));
        const float4 c01 = fetchTexel(i + int2(0, 1)), c11 = fetchTexel(i + int2(1, 1));
        return mix(mix(c00, c10, float4(f.x)), mix(c01, c11, float4(f.x)), float4(f.y));
    }

    // A filtered read of a render target (atstArefAfailRt.w == 3): the reflection map's copy of the frame with "Car
    // reflections: Smooth" (gs_hw.cpp gsHwSetTargetFilter): a tent filter over the texel's footprint and its
    // neighbours' (half-width filterSize.xy, source texels) at the source's own resolution (docs/game-internals.md 6g).
    // At most 16 taps per axis. Only the target pixels that are ever read get the filter (the paint reads the map one
    // target pixel per PS2 texel); the others take the GS's four taps (filterDest.xy: the target's own scale).
    float4 sampleRtFiltered(float2 uv) const
    {
        const float2 ds = fast::max(d->filterDest.xy, float2(1.0));
        const float2 P = floor(position);
        const float2 t = floor((P + float2(0.5)) / ds); // the PS2 texel this target pixel is in
        if (any(floor((t + float2(0.5)) * ds) != P))
            return sampleBilinear(uv); // not the pixel a texel read takes
        const float2 s = rtScale2();
        const float2 halfSize = fast::max(d->filterSize.xy, float2(0.5));
        const uint2 dims = uint2(tex.get_width(), tex.get_height());
        const int2 maxPx = min(int2(dims), int2(ceil(d->filterSize.zw * s))) - int2(1);
        const int2 p0 = clamp(int2(ceil((((uv - halfSize) + d->rtOrigin.xy) * s) - float2(0.5))), int2(0), maxPx);
        const int2 p1 = clamp(int2(floor((((uv + halfSize) + d->rtOrigin.xy) * s) - float2(0.5))), p0, maxPx);
        const int2 step = max(int2(1), ((p1 - p0) + int2(16)) / int2(16));
        float4 sum = float4(0.0);
        float weights = 0.0;
        for (int y = p0.y; y <= p1.y; y += step.y)
        {
            const float wy = fast::max(0.0, 1.0 - (abs((((float(y) + 0.5) / s.y) - d->rtOrigin.y) - uv.y) / halfSize.y));
            for (int x = p0.x; x <= p1.x; x += step.x)
            {
                const float w = wy * fast::max(0.0, 1.0 - (abs((((float(x) + 0.5) / s.x) - d->rtOrigin.x) - uv.x) / halfSize.x));
                sum += tex.read(uint2(int2(x, y)), 0) * w;
                weights += w;
            }
        }
        return (weights > 0.0) ? (sum * (255.0 / weights)) : fetchTexel(int2(floor(uv)));
    }

    float4 sampleTex(float2 uv)
    {
        if (kSampleMode == 2)
            return fetchTexel(int2(floor(uv)));
        if (kSampleMode == 3)
            return sampleBilinear(uv);
        if (kSampleMode == 4)
            return tex.sample(hwSampler, uv / float2(d->texSizeWrap.xy)) * 255.0;
        if (kSampleMode == 5)
            return sampleGather(uv);
        if (kSampleMode == 6)
            return sampleRtFull(uv);
        float4 r;
        if (d->atstArefAfailRt.w == 2)
            r = sampleRtFull(uv);
        else if (d->atstArefAfailRt.w == 3)
            r = sampleRtFiltered(uv); // only the full shader (mode 0) has it: drawSampleMode picks that one
        else if (d->linearIipFgeAte.x == 2)
            r = tex.sample(hwSampler, uv / float2(d->texSizeWrap.xy)) * 255.0; // the hardware sampler; the option
        else if (d->linearIipFgeAte.x >= 3)
            r = sampleGather(uv);
        else if (d->linearIipFgeAte.x == 0)
            r = fetchTexel(int2(floor(uv)));
        else
            r = sampleBilinear(uv);
        return r;
    }
};

struct DrawOut
{
    float4 color [[color(0)]];
    float4 blend [[color(0), index(1), function_constant(kDual)]];
    float depth [[depth(any), function_constant(kDepth)]];
};

fragment DrawOut gs_draw_ps(DrawIn i [[stage_in]], constant Draw &d [[buffer(0)]], texture2d<float> tex [[texture(0)]],
                            sampler hwSampler [[sampler(0)]])
{
    DrawOut o;
    Pixel px{&d, tex, hwSampler, i.pos.xy};
    // GS Z is Z24/Z32 / 2^n: written directly (with Metal's 0..1 depth the rasterised value is the same: kShaderDepth 0)
    if (kDepth)
        o.depth = i.depth;
    const float4 vc = floor((((d.linearIipFgeAte.y == 1) ? i.col : i.colFlat) * 255.0) + float4(0.5));
    float4 c = vc;
    if (kSampleMode != 1 && d.tmeTfxTccFst.x == 1)
    {
        const float2 uv = (d.tmeTfxTccFst.w == 1) ? i.stq.xy : ((i.stq.xy / float2(i.stq.z)) * float2(d.texSizeWrap.xy));
        const float4 t = px.sampleTex(uv);
        const int tfx = d.tmeTfxTccFst.y;
        const bool tcc = d.tmeTfxTccFst.z == 1;
        if (tfx == 0)
        {
            c.xyz = (t.xyz * vc.xyz) / float3(128.0);
            c.w = tcc ? ((t.w * vc.w) / 128.0) : vc.w;
        }
        else if (tfx == 1)
        {
            c.xyz = t.xyz;
            c.w = tcc ? t.w : vc.w;
        }
        else if (tfx == 2)
        {
            c.xyz = ((t.xyz * vc.xyz) / float3(128.0)) + float3(vc.w);
            c.w = tcc ? (t.w + vc.w) : vc.w;
        }
        else
        {
            c.xyz = ((t.xyz * vc.xyz) / float3(128.0)) + float3(vc.w);
            c.w = tcc ? t.w : vc.w;
        }
    }
    c = fast::clamp(floor(c), float4(0.0), float4(255.0));
    if (d.linearIipFgeAte.z == 1)
    {
        const float f = floor((i.fog * 255.0) + 0.5);
        c.xyz = floor(((c.xyz * f) + (d.fogColor.xyz * (255.0 - f))) / float3(255.0));
    }
    bool passed = true;
    if (d.linearIipFgeAte.w == 1)
    {
        const float a = c.w, r = float(d.atstArefAfailRt.y);
        const int atst = d.atstArefAfailRt.x;
        if (atst == 0) passed = false;
        else if (atst == 2) passed = a < r;
        else if (atst == 3) passed = a <= r;
        else if (atst == 4) passed = a == r;
        else if (atst == 5) passed = a >= r;
        else if (atst == 6) passed = a > r;
        else if (atst == 7) passed = a != r;
    }
    if (d.atstArefAfailRt.z == 0 && !passed)
        discard_fragment();
    if (d.atstArefAfailRt.z == 1 && passed)
        discard_fragment();
    const int bc = d.blendCPremul.x;
    const float cf = (bc == 0) ? (c.w / 128.0) : ((bc == 2) ? (d.targetRtFix.w / 128.0) : 1.0);
    float3 rgb = c.xyz;
    if (d.blendCPremul.y == 1)
        rgb *= cf;
    else if (d.blendCPremul.y == 2)
        rgb *= (1.0 + cf);
    o.color = float4(rgb / float3(255.0), c.w / 255.0);
    if (px.gatherMismatch)
        o.color = float4(1.0, 0.0, 1.0, 1.0);
    if (kDual)
        o.blend = float4(fast::min(cf, 1.0));
    return o;
}
