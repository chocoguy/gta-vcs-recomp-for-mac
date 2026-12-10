// The free on-foot camera (Keyboard > On-foot camera; docs/CONTROLS.md, game-internals.md 12b): on foot the camera stays
// where the mouse or the right stick puts it, as in a PC shooter. The game's follow camera is a camera on a string - each
// update it measures its heading from where it stood to where the player is now, so walking across the view drags it
// round after him - and it turns itself behind a walking player and away from a wall he walks along. A hook before its
// update (FUN_0029DAB0) moves where the camera stands with the player instead, and takes the turns away, as
// game/vcs_carcam.h does behind a vehicle. Movement keeps following the camera (the game's own rule), so with the
// camera still a sideways key runs him straight across the screen. L1 ("camera behind him") still turns it.
// VCS_FOOTCAM=0 leaves it out.
#pragma once

#include <cstdint>

class PS2Runtime;

namespace vcs::footcam
{
    // Hooks the follow-ped camera (FUN_0029DAB0).
    void install(PS2Runtime &runtime);

    // Keyboard > On-foot camera
    enum class Mode : int
    {
        Classic = 0,     // the game's camera: it follows behind him
        FreeMouse = 1,   // free while the keyboard and mouse are in use, the game's with a gamepad
        Free = 2,        // free with every device
    };
    void setMode(Mode mode);
}
