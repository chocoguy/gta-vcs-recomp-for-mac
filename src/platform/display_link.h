// The display's refresh times, for pacing host frames to the display instead of a timer (docs/PERFORMANCE.md 34).
// A CADisplayLink of the game's view runs on a thread of its own and publishes each refresh it reports; the frame
// pacer (platform::waitNextFrame) picks the refresh a frame is to be shown at and starts the frame early enough for it.
// macOS only (AppKit); the platform layer starts it once the window's Metal view exists.
#pragma once

#include <cstdint>

namespace platform::vsync
{
    // Follow the display `nsView` (an NSView *) is on: its refreshes from a CADisplayLink on a thread of its own.
    // Main thread. False when no link could be made (then the pacer keeps its timer).
    bool start(void *nsView);
    void stop();
    // The latest refresh the link reported (steady_clock ns: CLOCK_UPTIME_RAW, the clock of ps2x::hostNow) and the
    // display's refresh period (ns). False before the first report, or when the reports stopped (a hidden or
    // minimised window gets none): the pacer falls back to its timer then.
    bool latest(int64_t &vsyncNs, int64_t &periodNs);
    // The frame rate the link asks the display for (ProMotion panels change their refresh to it); 0: the display's.
    void setPreferredRate(double fps);
}
