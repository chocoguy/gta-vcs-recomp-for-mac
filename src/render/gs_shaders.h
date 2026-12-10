// The shaders of the presenter (shaders/present.metal), Dear ImGui (shaders/ui.metal) and the HW GS renderer
// (shaders/gs_draw.metal, shaders/gs_util.metal) for an RHI backend: functions of the MSL sources, gs_draw_ps specialised
// by function constants.
#pragma once

#include "rhi/rhi.h"

namespace render
{
    struct GsShaders
    {
        rhi::ShaderCode drawVS;
        rhi::ShaderCode worldVS;      // native VCS world draws
        rhi::ShaderCode litVS;        // native VCS lit / skinned models
        static constexpr int kSampleModes = 7;
        // [sample mode][dual]: the GS pixel shader specialised for one way of reading the texture (gs_draw.metal; 0: every
        // way, chosen per draw); dual: + the blend factor as the second output (Source1Alpha blending)
        rhi::ShaderCode drawPS[kSampleModes][2];
        rhi::ShaderCode quadVS;
        rhi::ShaderCode blitPS;
        rhi::ShaderCode fillColorPS;
        rhi::ShaderCode fillDepthPS;
        rhi::ShaderCode presentVS;    // the window's picture (render/presenter.cpp)
        rhi::ShaderCode presentPS;
        rhi::ShaderCode uiVS;         // Dear ImGui through the RHI (render/ui_renderer.cpp)
        rhi::ShaderCode uiPS;
        // drawPS without the depth output (kShaderDepth 0): the rasterised depth, early depth rejection on
        rhi::ShaderCode drawPSNoDepth[kSampleModes][2];
    };

    // The backend's shaders (empty for the null backend, which never runs them).
    const GsShaders &gsShaders(rhi::Backend backend);
}
