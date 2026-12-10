// See gs_shaders.h. The headers come from src/render/CMakeLists.txt: each shaders/<name>.metal's text as
// shaders/msl/<name>.h, array k_<name>_msl (tools/shaders.py header).
#include "render/gs_shaders.h"

#include "msl/gs_draw.h"
#include "msl/gs_util.h"
#include "msl/present.h"
#include "msl/ui.h"

namespace render
{
    namespace
    {
        template <size_t N> rhi::ShaderCode function(const char (&source)[N], const char *name)
        {
            rhi::ShaderCode c;
            c.data = source;
            c.size = N;
            c.function = name;
            return c;
        }

        // gs_draw_ps specialised: sample mode, dual source, shader depth (gs_draw.metal's function constants 0, 1, 2)
        rhi::ShaderCode drawPixel(int sampleMode, int dual, int shaderDepth)
        {
            rhi::ShaderCode c = function(k_gs_draw_msl, "gs_draw_ps");
            c.constants[0] = sampleMode;
            c.constants[1] = dual;
            c.constants[2] = shaderDepth;
            c.constantCount = 3;
            return c;
        }

        GsShaders make()
        {
            GsShaders s;
            s.drawVS = function(k_gs_draw_msl, "gs_draw_vs");
            s.worldVS = function(k_gs_draw_msl, "gs_world_vs");
            s.litVS = function(k_gs_draw_msl, "gs_lit_vs");
            for (int mode = 0; mode < GsShaders::kSampleModes; ++mode)
                for (int dual = 0; dual < 2; ++dual)
                {
                    s.drawPS[mode][dual] = drawPixel(mode, dual, 1);
                    s.drawPSNoDepth[mode][dual] = drawPixel(mode, dual, 0);
                }
            s.quadVS = function(k_gs_util_msl, "gs_quad_vs");
            s.blitPS = function(k_gs_util_msl, "gs_blit_ps");
            s.fillColorPS = function(k_gs_util_msl, "gs_fill_color_ps");
            s.fillDepthPS = function(k_gs_util_msl, "gs_fill_depth_ps");
            s.presentVS = function(k_present_msl, "present_vs");
            s.presentPS = function(k_present_msl, "present_ps");
            s.uiVS = function(k_ui_msl, "ui_vs");
            s.uiPS = function(k_ui_msl, "ui_ps");
            return s;
        }
    }

    const GsShaders &gsShaders(rhi::Backend backend)
    {
        static const GsShaders msl = make();
        if (backend == rhi::Backend::Metal)
            return msl;
        static const GsShaders none{};
        return none;
    }
}
