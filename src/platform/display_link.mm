// See display_link.h. A CADisplayLink of the game's view (NSView displayLinkWithTarget:, macOS 14+: it follows the
// display the window is on) added to the run loop of a thread of its own, so its reports never wait for the main
// thread (which sleeps in the pacer, or works on a frame). Each report: the refresh that just happened (timestamp)
// and the display's period (targetTimestamp - timestamp). Objective-C++ with ARC.
#include "platform/display_link.h"

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>

#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>

#if !__has_feature(objc_arc)
#error "display_link.mm is built with ARC (-fobjc-arc)"
#endif

namespace
{
    std::atomic<int64_t> g_vsyncNs{0}, g_periodNs{0}, g_reportedNs{0};
    std::atomic<double> g_preferredRate{0.0};
    std::atomic<bool> g_stop{false};
    double g_appliedRate = -1.0; // the link's thread
    CADisplayLink *g_link = nil;
    NSThread *g_thread = nil;
    double g_offsetNs = 0.0; // steady_clock ns - mach seconds x 1e9 (set at start; ~0: the same clock)

    int64_t steadyNow()
    {
        return std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
    }
}

@interface VcsVsyncTarget : NSObject
- (void)tick:(CADisplayLink *)link;
@end

@implementation VcsVsyncTarget
- (void)tick:(CADisplayLink *)link
{
    const double period = (link.targetTimestamp - link.timestamp) * 1e9;
    if (period > 1e6 && period < 1e8) // 10-1000 Hz
        g_periodNs.store(static_cast<int64_t>(std::llround(period)), std::memory_order_relaxed);
    g_vsyncNs.store(static_cast<int64_t>(std::llround(link.timestamp * 1e9 + g_offsetNs)), std::memory_order_relaxed);
    g_reportedNs.store(steadyNow(), std::memory_order_release);
    const double rate = g_preferredRate.load(std::memory_order_relaxed);
    if (rate != g_appliedRate)
    {
        g_appliedRate = rate;
        link.preferredFrameRateRange = rate > 0.0 ? CAFrameRateRangeMake(static_cast<float>(rate), static_cast<float>(rate),
                                                                         static_cast<float>(rate))
                                                  : CAFrameRateRangeDefault;
    }
}
@end

namespace platform::vsync
{
    bool start(void *nsView)
    {
        if (g_link || !nsView)
            return g_link != nil;
        @autoreleasepool
        {
            NSView *view = (__bridge NSView *)nsView;
            g_offsetNs = static_cast<double>(steadyNow()) - CACurrentMediaTime() * 1e9;
            VcsVsyncTarget *target = [VcsVsyncTarget new];
            CADisplayLink *link = [view displayLinkWithTarget:target selector:@selector(tick:)];
            if (!link)
            {
                std::fprintf(stderr, "[vsync] no display link for the window: frames paced by the timer\n");
                return false;
            }
            g_link = link;
            g_stop.store(false);
            g_thread = [[NSThread alloc] initWithBlock:^{
              @autoreleasepool
              {
                  [link addToRunLoop:NSRunLoop.currentRunLoop forMode:NSRunLoopCommonModes];
                  while (!g_stop.load(std::memory_order_relaxed))
                      @autoreleasepool
                      {
                          [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
                                                 beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.25]];
                      }
                  [link invalidate];
              }
            }];
            g_thread.name = @"vcs display link";
            g_thread.qualityOfService = NSQualityOfServiceUserInteractive;
            [g_thread start];
            std::fprintf(stderr, "[vsync] following the display's refresh (CADisplayLink)\n");
            return true;
        }
    }

    void stop()
    {
        if (!g_link)
            return;
        g_stop.store(true);
        g_link = nil; // the thread invalidates it and ends within 0.25 s
        g_thread = nil;
        g_reportedNs.store(0);
    }

    bool latest(int64_t &vsyncNs, int64_t &periodNs)
    {
        const int64_t reported = g_reportedNs.load(std::memory_order_acquire);
        // reports stop for a hidden, minimised or covered window: 100 ms without one and the timer paces again
        if (!reported || steadyNow() - reported > 100000000ll)
            return false;
        vsyncNs = g_vsyncNs.load(std::memory_order_relaxed);
        periodNs = g_periodNs.load(std::memory_order_relaxed);
        return vsyncNs > 0 && periodNs > 0;
    }

    void setPreferredRate(double fps) { g_preferredRate.store(fps > 0.0 ? fps : 0.0, std::memory_order_relaxed); }
}
