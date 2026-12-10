// See vcs_footcam.h and game-internals.md 12b ("On foot: the stick, the camera on its string, walls").
#include "game/vcs_footcam.h"
#include "game/vcs_input.h"

#include "ps2_runtime.h"
#include "ps2_runtime_macros.h"
#include "runtime/ps2_control.h"

#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>

namespace vcs::footcam
{
    namespace
    {
        constexpr uint32_t kRamMask = 0x01FFFFFFu;
        constexpr uint32_t kFollowPed = 0x0029DAB0u; // the camera following the player on foot (mode 4), a0 the CCam
        constexpr uint32_t kTheCamera = 0x006F44D0u;
        constexpr uint32_t kActiveCam = kTheCamera + 0x50u; // byte: which of Cams[3] is active
        constexpr uint32_t kCams = kTheCamera + 0x70u, kCamSize = 0x270u;
        constexpr uint32_t kCamModeFollowPed = 4;
        // the CCam: +0x130 / +0x140 the pitch / heading speeds, +0x220 / +0x230 where it stands (its heading and pitch
        // are measured from these at the next update: the string)
        constexpr uint32_t kCamPitchSpeed = 0x130u, kCamHeadingSpeed = 0x140u;
        constexpr uint32_t kCamPoints[2] = {0x220u, 0x230u};
        constexpr uint32_t kPlayerPed = 0x004E4910u; // CWorld::Players[0].m_pPed
        constexpr uint32_t kEntityPos = 0x30u;
        // the cap of the update's turn behind a walking player, a step: the tuning table outdoors (0x487B30 + 0x2C) and
        // indoors (+ 0x3C); every automatic turn goes through it (game-internals.md 12b)
        constexpr uint32_t kTurnCaps[2] = {0x00487B5Cu, 0x00487B98u};
        constexpr uint32_t kWallTurn = 0x00487E54u;  // the turn away from a wall he walks along, added to beta a frame
        constexpr uint32_t kBehindTurn = 0x00487E10u; // set while the update turns the camera behind him (L1, a gun)
        constexpr uint32_t kPad0 = 0x005147A8u;       // CPad 0: +0xA L1 (s16), "camera behind him" on foot
        constexpr uint32_t kFrameCounter = 0x004CD124u; // CTimer::m_FrameCounter
        constexpr float kTeleport = 10.0f;            // a move longer than this in a frame is a jump, not a walk

        uint8_t *g_rdram = nullptr;
        PS2Runtime::RecompiledFunction g_orig = nullptr;
        std::atomic<int> g_mode{static_cast<int>(Mode::Free)};

        // game thread
        bool g_free = false;        // the last update was free
        bool g_capsOff = false;
        float g_caps[2] = {};
        bool g_behind = false;      // L1 asked for the camera behind him: the update's turn is let through until done
        uint32_t g_frame = 0, g_ped = 0;
        float g_lastPos[3] = {};
        std::atomic<uint32_t> g_updates{0}; // free updates, for the control command

        uint32_t rd32(uint32_t a)
        {
            uint32_t v;
            std::memcpy(&v, g_rdram + (a & kRamMask), 4);
            return v;
        }
        int16_t rd16(uint32_t a)
        {
            int16_t v;
            std::memcpy(&v, g_rdram + (a & kRamMask), 2);
            return v;
        }
        float rdf(uint32_t a)
        {
            float v;
            std::memcpy(&v, g_rdram + (a & kRamMask), 4);
            return v;
        }
        void wrf(uint32_t a, float v) { std::memcpy(g_rdram + (a & kRamMask), &v, 4); }

        // The update's own turns: off while free, the game's otherwise (and for L1's turn behind him).
        void capsOff(bool off)
        {
            if (off == g_capsOff)
                return;
            for (int i = 0; i < 2; ++i)
            {
                if (off)
                    g_caps[i] = rdf(kTurnCaps[i]);
                wrf(kTurnCaps[i], off ? 0.0f : g_caps[i]);
            }
            g_capsOff = off;
        }

        bool wanted()
        {
            const Mode mode = static_cast<Mode>(g_mode.load(std::memory_order_relaxed));
            if (mode == Mode::Free)
                return true;
            return mode == Mode::FreeMouse && vcs::input::lastDevice() == vcs::input::Device::Keyboard;
        }

        // Before the game's update of the on-foot camera (the player has moved this frame).
        void prepare(uint32_t cam)
        {
            const uint32_t ped = rd32(kPlayerPed);
            const bool usable = wanted() && ped && cam == kCams + g_rdram[kActiveCam] * kCamSize &&
                                (rd32(cam) & 0xFFFFu) == kCamModeFollowPed;
            const uint32_t frame = rd32(kFrameCounter);
            // a frame without this camera (a car, a cutscene) or another ped: nothing to carry over
            const bool fresh = !g_free || frame - g_frame > 1 || ped != g_ped;
            g_frame = frame;
            g_ped = ped;
            if (!usable)
            {
                capsOff(false);
                g_free = false;
                g_behind = false;
                return;
            }
            float moved[3];
            bool jumped = false;
            for (int i = 0; i < 3; ++i)
            {
                const float now = rdf(ped + kEntityPos + i * 4);
                moved[i] = fresh ? 0.0f : now - g_lastPos[i];
                g_lastPos[i] = now;
                jumped = jumped || std::fabs(moved[i]) > kTeleport;
            }
            if (fresh)
            {
                // speeds left from the game's camera stop here: it goes only where it is turned from now on
                wrf(cam + kCamHeadingSpeed, 0.0f);
                wrf(cam + kCamPitchSpeed, 0.0f);
            }
            g_free = true;
            g_updates.fetch_add(1, std::memory_order_relaxed);

            // where it stands moves with him: its heading and pitch, measured from there, stay as they are
            if (!jumped)
                for (uint32_t off : kCamPoints)
                    for (int i = 0; i < 3; ++i)
                        wrf(cam + off + i * 4, rdf(cam + off + i * 4) + moved[i]);
            // no turn away from a wall he walks along
            wrf(kWallTurn, 0.0f);
            // L1 puts it behind him through the same cap: let that turn through until it is done
            if (rd16(kPad0 + 0xA) != 0)
                g_behind = true;
            else if (rd32(kBehindTurn) == 0)
                g_behind = false;
            capsOff(!g_behind);
        }

        // FUN_0029DAB0 (CCam::Process's case for mode 4): the free camera's say first, then the game's update.
        PS2_GUEST_CC void followPed(uint8_t *rdram, R5900Context *ctx, PS2Runtime *runtime)
        {
            prepare(GPR_U32(ctx, 4));
            g_orig(rdram, ctx, runtime);
        }
    }

    void install(PS2Runtime &runtime)
    {
        g_rdram = runtime.memory().getRDRAM();
        if (const char *e = std::getenv("VCS_FOOTCAM"); e && e[0] == '0')
        {
            std::fprintf(stderr, "[footcam] off (VCS_FOOTCAM=0)\n");
            return;
        }
        g_orig = runtime.lookupFunction(kFollowPed);
        if (!g_orig)
            return;
        runtime.replaceFunction(kFollowPed, &followPed);
        // footcam -> ok free=<0|1> updates=<n> (tools/controls_check.py)
        ps2control::addCommand("footcam", [](const std::string &, ps2control::Reply reply) {
            reply("ok free=" + std::to_string(g_capsOff ? 1 : 0) +
                  " updates=" + std::to_string(g_updates.load(std::memory_order_relaxed)));
        });
    }

    void setMode(Mode mode) { g_mode.store(static_cast<int>(mode), std::memory_order_relaxed); }
}
