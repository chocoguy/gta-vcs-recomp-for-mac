// macOS implementation of platform.h (docs/MACOS.md): an AppKit window and event loop, the keyboard from the event
// stream, the mouse's raw motion from GameController (GCMouse: unaccelerated), gamepads through GameController (rumble
// through CoreHaptics), sound through a CoreAudio output unit, and Dear ImGui's macOS backend. No SDL since 2026-12-09
// (DECISIONS.md). Objective-C++ with ARC.
#include "platform/platform.h"
#include "platform/display_link.h"
#include "platform/deflate.h"

#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Carbon/Carbon.h> // kVK_* key codes (HIToolbox/Events.h: constants only)
#import <CoreAudio/CoreAudio.h>
#import <CoreHaptics/CoreHaptics.h>
#import <GameController/GameController.h>
#import <QuartzCore/QuartzCore.h>
#include <mach/mach_time.h>

#include "imgui.h"
#include "imgui_impl_osx.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <vector>

namespace platform
{
    namespace
    {
        void windowCloseRequested();
        void windowMovedOrResized();
        void windowFocusLost();
        void windowFullscreenChanged(bool on);
    }
}

// The game's view: its backing layer is the CAMetalLayer the renderer draws into (metalLayer). Keys are read from the
// event stream (pumpEvents), so the view only swallows them (no beep for a key nothing handled).
@interface VcsMetalView : NSView
@end

@implementation VcsMetalView
- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame]))
    {
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
    }
    return self;
}
- (CALayer *)makeBackingLayer { return [CAMetalLayer layer]; }
- (BOOL)wantsUpdateLayer { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (void)keyDown:(NSEvent *)event {}
- (void)keyUp:(NSEvent *)event {}
- (void)flagsChanged:(NSEvent *)event {}
- (void)viewDidChangeBackingProperties
{
    [super viewDidChangeBackingProperties];
    if (self.window)
        self.layer.contentsScale = self.window.backingScaleFactor; // the screen's own pixels (Retina)
}
@end

@interface VcsWindowDelegate : NSObject <NSWindowDelegate>
@end

@implementation VcsWindowDelegate
- (BOOL)windowShouldClose:(NSWindow *)sender
{
    platform::windowCloseRequested();
    return NO; // the runtime shuts down and closes it
}
- (void)windowDidMove:(NSNotification *)n { platform::windowMovedOrResized(); }
- (void)windowDidResize:(NSNotification *)n { platform::windowMovedOrResized(); }
- (void)windowDidResignKey:(NSNotification *)n { platform::windowFocusLost(); }
- (void)windowDidEnterFullScreen:(NSNotification *)n { platform::windowFullscreenChanged(true); }
- (void)windowDidExitFullScreen:(NSNotification *)n { platform::windowFullscreenChanged(false); }
@end

// Quit from the menu or the Dock: the runtime's own shutdown (quitRequested), not AppKit's exit
@interface VcsAppDelegate : NSObject <NSApplicationDelegate>
@end

@implementation VcsAppDelegate
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender
{
    platform::windowCloseRequested();
    return NSTerminateCancel;
}
@end

namespace platform
{
    namespace
    {
        NSWindow *g_window = nil;
        VcsMetalView *g_view = nil;
        VcsWindowDelegate *g_windowDelegate = nil;
        VcsAppDelegate *g_appDelegate = nil;
        id<NSObject> g_activity = nil; // App Nap and timer coalescing off while the game runs
        NSMutableArray<id<NSObject>> *g_observers = nil; // the device notifications' (removed at shutdown)
        bool g_quit = false;
        bool g_imgui = false;
        bool g_vsyncStarted = false;
        uint64_t g_nextFrameNs = 0;
        std::atomic<uint64_t> g_framePeriodNs{1000000000ull / 60u}; // setFrameRate

        std::array<std::atomic<bool>, KEY_COUNT> g_keys{};
        std::array<bool, KEY_COUNT> g_keysPrev{}; // main thread
        std::array<bool, KEY_COUNT> g_keysPressed{};
        std::array<bool, KEY_COUNT> g_eventKeys{};  // keys down by the event stream (main thread)
        bool g_capsPulse = false;                    // Caps Lock: a press per toggle (macOS sends no key up)
        std::array<std::atomic<bool>, MOUSE_BUTTON_COUNT> g_mouse{};
        std::atomic<float> g_mouseX{0.0f}, g_mouseY{0.0f}; // mousePosition
        std::atomic<bool> g_mouseOver{false};

        // gamepads (GameController): the first with an extended profile
        GCController *g_controller = nil;
        std::array<std::atomic<bool>, GAMEPAD_BUTTON_COUNT> g_padButtons{};
        std::array<std::atomic<float>, AXIS_COUNT> g_padAxes{};
        std::atomic<bool> g_padConnected{false};
        std::atomic<int> g_padFamily{0}; // GamepadFamily
        std::string g_padName;
        dispatch_queue_t g_inputQueue = nullptr; // GameController's handlers: off the main thread, as input arrives

        // sound (audioOpen): the default output device's unit, pulled by `fill`
        AudioComponentInstance g_audioUnit = nullptr;
        AudioFill g_audioFill = nullptr;

        // window placement (setStartPlacement / onPlacementChanged); main thread. Rectangles are the content area in
        // desktop coordinates with the origin at the top left of the primary screen (y down), as SDL's were, so vcs.ini's
        // window.* keep their meaning.
        WindowPlacement g_startPlacement;
        bool g_hasStartPlacement = false;
        PlacementChanged g_placementChanged = nullptr;
        bool g_trackPlacement = false; // a visible window
        NSRect g_normalRect = NSZeroRect; // the last restored (not zoomed / minimized / full screen) content area
        bool g_maximized = false;
        uint64_t g_placementDirtyNs = 0; // time of the last move / resize not reported yet
        WindowPlacement g_reported;      // what the callback last saw (or what the window opened with)
        constexpr uint64_t kPlacementSettleNs = 500000000ull;

        // full screen (setFullscreen); main thread
        bool g_fullscreen = false;
        bool g_hiddenWindow = false;
        std::atomic<int64_t> g_snapshotNs{0}; // inputSnapshotNs
        // frame lead (setFrameLead), main thread
        uint64_t g_leadNs = 0;
        FrameLead g_atLead = nullptr;
        bool g_leadRan = false;
        bool g_slept = false; // the last waitNextFrame waited (frameSlept)
        // display-locked pacing (setDisplayPaced), main thread
        bool g_displayPaced = false;
        int64_t g_renderBudgetNs = 12000000; // setRenderBudget; until measured, 12 ms
        int64_t g_lastTargetNs = 0, g_presentTargetNs = 0;
        bool g_pacingReported = false, g_pacingByDisplay = false;
        // keyPressed edges seen by input refreshes between frames, reported at the next frame-start pump
        std::array<bool, KEY_COUNT> g_edgesPending{};
        std::atomic<uint64_t> g_mouseMovedNs{0};
        bool g_idleCursorHidden = false; // full screen: hidden while the mouse is still
        bool g_cursorHidden = false;     // NSCursor hide applied (captured or idle)
        constexpr uint64_t kCursorIdleNs = 2000000000ull;

        // mouse capture and wheel notches (main thread); motion for takeMouseMotion (any thread). Two sources: GCMouse's
        // raw counts (the input queue) and the event stream's deltas, which carry the system's pointer acceleration -
        // the fallback (VCS_MOUSE_RAW=0, or no GCMouse reporting).
        bool g_wantCapture = false;
        bool g_captured = false;
        std::atomic<bool> g_capturedNow{false};
        std::mutex g_motionMutex;
        float g_rawX = 0.0f, g_rawY = 0.0f;       // GCMouse
        float g_eventX = 0.0f, g_eventY = 0.0f;   // NSEvent
        uint64_t g_rawLastNs = 0;                 // GCMouse's last motion
        double g_rawSum = 0.0, g_eventSum = 0.0;  // VCS_MOUSE_LOG: both sources' distance, for the ratio
        float g_wheelAccum = 0.0f;                // precise (trackpad) scrolling, in points, towards a notch
        struct WheelPulses // one direction's notches, played out as short presses
        {
            int pending = 0;
            uint64_t phaseEndNs = 0; // end of the current down or up half
            bool down = false;
        };
        WheelPulses g_wheel[2]; // up, down
        constexpr uint64_t kWheelHalfNs = 50000000ull;

        // vibration (gamepadRumble): wanted motor levels 0..65535, applied by pumpEvents
        std::atomic<uint32_t> g_rumbleWanted{0}; // low << 16 | high
        uint32_t g_rumbleSent = 0;

        int64_t steadyNowNs()
        {
            return std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
        }

        uint64_t nowNs() { return static_cast<uint64_t>(steadyNowNs()); }

        bool rawMouseAllowed()
        {
            static const bool on = [] {
                const char *e = std::getenv("VCS_MOUSE_RAW");
                return !(e && e[0] == '0');
            }();
            return on;
        }

        // ---- keys ---------------------------------------------------------------------------------------------------
        // macOS virtual key codes (physical positions) for the keys platform.h names
        const std::array<int16_t, 128> &keyTable()
        {
            static const std::array<int16_t, 128> table = [] {
                std::array<int16_t, 128> t{};
                const struct
                {
                    int vk, key;
                } map[] = {
                    {kVK_ANSI_A, KEY_A}, {kVK_ANSI_B, KEY_B}, {kVK_ANSI_C, KEY_C}, {kVK_ANSI_D, KEY_D}, {kVK_ANSI_E, KEY_E},
                    {kVK_ANSI_F, KEY_F}, {kVK_ANSI_G, KEY_G}, {kVK_ANSI_H, KEY_H}, {kVK_ANSI_I, KEY_I}, {kVK_ANSI_J, KEY_J},
                    {kVK_ANSI_K, KEY_K}, {kVK_ANSI_L, KEY_L}, {kVK_ANSI_M, KEY_M}, {kVK_ANSI_N, KEY_N}, {kVK_ANSI_O, KEY_O},
                    {kVK_ANSI_P, KEY_P}, {kVK_ANSI_Q, KEY_Q}, {kVK_ANSI_R, KEY_R}, {kVK_ANSI_S, KEY_S}, {kVK_ANSI_T, KEY_T},
                    {kVK_ANSI_U, KEY_U}, {kVK_ANSI_V, KEY_V}, {kVK_ANSI_W, KEY_W}, {kVK_ANSI_X, KEY_X}, {kVK_ANSI_Y, KEY_Y},
                    {kVK_ANSI_Z, KEY_Z},
                    {kVK_ANSI_0, KEY_ZERO}, {kVK_ANSI_1, KEY_ONE}, {kVK_ANSI_2, KEY_TWO}, {kVK_ANSI_3, KEY_THREE},
                    {kVK_ANSI_4, KEY_FOUR}, {kVK_ANSI_5, KEY_FIVE}, {kVK_ANSI_6, KEY_SIX}, {kVK_ANSI_7, KEY_SEVEN},
                    {kVK_ANSI_8, KEY_EIGHT}, {kVK_ANSI_9, KEY_NINE},
                    {kVK_Space, KEY_SPACE}, {kVK_ANSI_Quote, KEY_APOSTROPHE}, {kVK_ANSI_Comma, KEY_COMMA},
                    {kVK_ANSI_Minus, KEY_MINUS}, {kVK_ANSI_Period, KEY_PERIOD}, {kVK_ANSI_Slash, KEY_SLASH},
                    {kVK_ANSI_Semicolon, KEY_SEMICOLON}, {kVK_ANSI_Equal, KEY_EQUAL}, {kVK_ANSI_LeftBracket, KEY_LEFT_BRACKET},
                    {kVK_ANSI_Backslash, KEY_BACKSLASH}, {kVK_ANSI_RightBracket, KEY_RIGHT_BRACKET}, {kVK_ANSI_Grave, KEY_GRAVE},
                    {kVK_Escape, KEY_ESCAPE}, {kVK_Return, KEY_ENTER}, {kVK_Tab, KEY_TAB}, {kVK_Delete, KEY_BACKSPACE},
                    {kVK_Help, KEY_INSERT}, {kVK_ForwardDelete, KEY_DELETE}, {kVK_RightArrow, KEY_RIGHT},
                    {kVK_LeftArrow, KEY_LEFT}, {kVK_DownArrow, KEY_DOWN}, {kVK_UpArrow, KEY_UP}, {kVK_PageUp, KEY_PAGE_UP},
                    {kVK_PageDown, KEY_PAGE_DOWN}, {kVK_Home, KEY_HOME}, {kVK_End, KEY_END},
                    {kVK_F1, KEY_F1}, {kVK_F2, KEY_F2}, {kVK_F3, KEY_F3}, {kVK_F4, KEY_F4}, {kVK_F5, KEY_F5}, {kVK_F6, KEY_F6},
                    {kVK_F7, KEY_F7}, {kVK_F8, KEY_F8}, {kVK_F9, KEY_F9}, {kVK_F10, KEY_F10}, {kVK_F11, KEY_F11},
                    {kVK_F12, KEY_F12},
                    {kVK_ANSI_Keypad0, KEY_KP_0}, {kVK_ANSI_Keypad1, KEY_KP_1}, {kVK_ANSI_Keypad2, KEY_KP_2},
                    {kVK_ANSI_Keypad3, KEY_KP_3}, {kVK_ANSI_Keypad4, KEY_KP_4}, {kVK_ANSI_Keypad5, KEY_KP_5},
                    {kVK_ANSI_Keypad6, KEY_KP_6}, {kVK_ANSI_Keypad7, KEY_KP_7}, {kVK_ANSI_Keypad8, KEY_KP_8},
                    {kVK_ANSI_Keypad9, KEY_KP_9}, {kVK_ANSI_KeypadDecimal, KEY_KP_DECIMAL},
                    {kVK_ANSI_KeypadDivide, KEY_KP_DIVIDE}, {kVK_ANSI_KeypadMultiply, KEY_KP_MULTIPLY},
                    {kVK_ANSI_KeypadMinus, KEY_KP_SUBTRACT}, {kVK_ANSI_KeypadPlus, KEY_KP_ADD},
                    {kVK_ANSI_KeypadEnter, KEY_KP_ENTER},
                    {kVK_Shift, KEY_LEFT_SHIFT}, {kVK_Control, KEY_LEFT_CONTROL}, {kVK_Option, KEY_LEFT_ALT},
                    {kVK_RightShift, KEY_RIGHT_SHIFT}, {kVK_RightControl, KEY_RIGHT_CONTROL}, {kVK_RightOption, KEY_RIGHT_ALT},
                    {kVK_CapsLock, KEY_CAPS_LOCK},
                };
                for (const auto &m : map)
                    t[static_cast<size_t>(m.vk)] = static_cast<int16_t>(m.key);
                return t;
            }();
            return table;
        }

        int keyFor(unsigned short keyCode) { return keyCode < 128 ? keyTable()[keyCode] : 0; }

        // a modifier's own bit in the event's flags (IOLLEvent.h's NX_DEVICE*KEYMASK): left and right apart
        bool modifierDown(unsigned short keyCode, NSEventModifierFlags flags)
        {
            switch (keyCode)
            {
            case kVK_Shift: return flags & 0x00000002;
            case kVK_RightShift: return flags & 0x00000004;
            case kVK_Control: return flags & 0x00000001;
            case kVK_RightControl: return flags & 0x00002000;
            case kVK_Option: return flags & 0x00000020;
            case kVK_RightOption: return flags & 0x00000040;
            default: return false;
            }
        }

        // ---- gamepads -----------------------------------------------------------------------------------------------
        GamepadFamily familyOf(GCController *c)
        {
            if (!c)
                return GamepadFamily::None;
            GCExtendedGamepad *pad = c.extendedGamepad;
            if ([pad isKindOfClass:[GCDualSenseGamepad class]] || [pad isKindOfClass:[GCDualShockGamepad class]])
                return GamepadFamily::PlayStation;
            if ([pad isKindOfClass:[GCXboxGamepad class]])
                return GamepadFamily::Xbox;
            NSString *kind = [NSString stringWithFormat:@"%@ %@", c.productCategory ?: @"", c.vendorName ?: @""];
            if ([kind rangeOfString:@"Switch" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [kind rangeOfString:@"Joy-Con" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [kind rangeOfString:@"Nintendo" options:NSCaseInsensitiveSearch].location != NSNotFound)
                return GamepadFamily::Nintendo;
            return GamepadFamily::Other;
        }

        // Rumble through CoreHaptics: a continuous pattern per motor, its intensity followed by dynamic parameters.
        // Left handle = the large slow motor (low), right = the small fast one (high); a pad with one locality gets the
        // stronger of the two.
        struct Motor
        {
            CHHapticEngine *engine = nil;
            id<CHHapticAdvancedPatternPlayer> player = nil;
            bool failed = false;
        };
        Motor g_motors[2];
        bool g_motorsSplit = false;

        void resetMotors()
        {
            for (Motor &m : g_motors)
            {
                if (m.player)
                    [m.player stopAtTime:CHHapticTimeImmediate error:nil];
                if (m.engine)
                    [m.engine stopWithCompletionHandler:nil];
                m = Motor{};
            }
        }

        void setMotor(Motor &m, GCHapticsLocality locality, float level, float sharpness)
        {
            if (level <= 0.0f)
            {
                if (m.player)
                    [m.player stopAtTime:CHHapticTimeImmediate error:nil];
                m.player = nil;
                return;
            }
            if (m.failed || !g_controller.haptics)
                return;
            NSError *error = nil;
            if (!m.engine)
            {
                m.engine = [g_controller.haptics createEngineWithLocality:locality];
                if (!m.engine || ![m.engine startAndReturnError:&error])
                {
                    std::fprintf(stderr, "[platform] rumble: no haptics engine (%s)\n",
                                 error ? error.localizedDescription.UTF8String : "none for this pad");
                    m = Motor{};
                    m.failed = true;
                    return;
                }
                CHHapticEngine *engine = m.engine;
                Motor *motor = &m;
                m.engine.resetHandler = ^{ // the haptics server restarted: start again, a new player at the next change
                  [engine startAndReturnError:nil];
                  dispatch_async(dispatch_get_main_queue(), ^{
                    motor->player = nil;
                    g_rumbleSent = ~0u;
                  });
                };
            }
            if (!m.player)
            {
                CHHapticEventParameter *intensity =
                    [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1.0f];
                CHHapticEventParameter *sharp =
                    [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:sharpness];
                CHHapticEvent *event = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                                                     parameters:@[intensity, sharp]
                                                                   relativeTime:0
                                                                       duration:30.0];
                CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithEvents:@[event] parameters:@[] error:&error];
                m.player = pattern ? [m.engine createAdvancedPlayerWithPattern:pattern error:&error] : nil;
                if (!m.player)
                    return;
                m.player.loopEnabled = YES;
                [m.player startAtTime:CHHapticTimeImmediate error:&error];
            }
            CHHapticDynamicParameter *p =
                [[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl
                                                                value:level
                                                         relativeTime:0];
            [m.player sendParameters:@[p] atTime:CHHapticTimeImmediate error:nil];
        }

        void applyRumble(uint32_t rumble)
        {
            const float low = static_cast<float>(rumble >> 16) / 65535.0f, high = static_cast<float>(rumble & 0xFFFF) / 65535.0f;
            if (g_motorsSplit)
            {
                setMotor(g_motors[0], GCHapticsLocalityLeftHandle, low, 0.3f);
                setMotor(g_motors[1], GCHapticsLocalityRightHandle, high, 0.9f);
            }
            else
                setMotor(g_motors[0], GCHapticsLocalityDefault, std::max(low, high), 0.5f);
        }

        void useController(GCController *c)
        {
            if (c == g_controller)
                return;
            resetMotors();
            g_controller = c;
            g_padName = c ? std::string(c.vendorName.UTF8String ?: "Gamepad") : std::string();
            g_padFamily.store(static_cast<int>(familyOf(c)), std::memory_order_relaxed);
            g_rumbleSent = ~0u; // sent again to the new pad
            if (!c)
                return;
            c.handlerQueue = g_inputQueue;
            NSSet<GCHapticsLocality> *where = c.haptics.supportedLocalities;
            g_motorsSplit = [where containsObject:GCHapticsLocalityLeftHandle] && [where containsObject:GCHapticsLocalityRightHandle];
            std::fprintf(stderr, "[platform] gamepad: %s (%s)\n", g_padName.c_str(),
                         c.productCategory ? c.productCategory.UTF8String : "?");
        }

        void pickController()
        {
            GCController *pick = nil;
            for (GCController *c in GCController.controllers)
                if (c.extendedGamepad)
                {
                    pick = c;
                    break;
                }
            useController(pick);
        }

        void snapshotGamepad()
        {
            GCExtendedGamepad *pad = g_controller ? [g_controller capture].extendedGamepad : nil;
            g_padConnected.store(pad != nil, std::memory_order_relaxed);
            GCControllerButtonInput *buttons[GAMEPAD_BUTTON_COUNT] = {
                pad.buttonA, pad.buttonB, pad.buttonX, pad.buttonY, pad.buttonOptions, pad.buttonMenu,
                pad.leftThumbstickButton, pad.rightThumbstickButton, pad.leftShoulder, pad.rightShoulder,
                pad.dpad.up, pad.dpad.down, pad.dpad.left, pad.dpad.right,
            };
            for (int b = 0; b < GAMEPAD_BUTTON_COUNT; ++b)
                g_padButtons[b].store(buttons[b] && buttons[b].isPressed, std::memory_order_relaxed);
            // sticks: GameController's y is up, platform.h's down
            const float axes[AXIS_COUNT] = {
                pad ? pad.leftThumbstick.xAxis.value : 0.0f,  pad ? -pad.leftThumbstick.yAxis.value : 0.0f,
                pad ? pad.rightThumbstick.xAxis.value : 0.0f, pad ? -pad.rightThumbstick.yAxis.value : 0.0f,
                pad ? pad.leftTrigger.value : 0.0f,           pad ? pad.rightTrigger.value : 0.0f,
            };
            for (int a = 0; a < AXIS_COUNT; ++a)
                g_padAxes[a].store(std::clamp(axes[a], -1.0f, 1.0f), std::memory_order_relaxed);
        }

        // ---- the mouse ----------------------------------------------------------------------------------------------
        void watchMouse(GCMouse *mouse)
        {
            mouse.handlerQueue = g_inputQueue;
            mouse.mouseInput.mouseMovedHandler = ^(GCMouseInput *, float dx, float dy) {
              if (!g_capturedNow.load(std::memory_order_relaxed))
                  return;
              g_mouseMovedNs.store(nowNs(), std::memory_order_relaxed);
              std::lock_guard<std::mutex> lock(g_motionMutex);
              g_rawX += dx;
              g_rawY -= dy; // GameController's y is up, the motion's is down
              g_rawLastNs = nowNs();
              g_rawSum += std::hypot(dx, dy);
            };
        }

        // the primary screen's height: Cocoa's desktop has its origin at the bottom left, platform.h's at the top left
        CGFloat desktopHeight() { return NSScreen.screens.count ? NSScreen.screens[0].frame.size.height : 0.0; }

        NSRect toTopLeft(NSRect r) { return NSMakeRect(r.origin.x, desktopHeight() - NSMaxY(r), r.size.width, r.size.height); }
        NSRect fromTopLeft(NSRect r) { return toTopLeft(r); } // the same flip both ways

        void applyCursor()
        {
            const bool hide = g_captured || g_idleCursorHidden;
            if (hide == g_cursorHidden)
                return;
            g_cursorHidden = hide;
            hide ? [NSCursor hide] : [NSCursor unhide];
            if (ImGui::GetCurrentContext()) // Dear ImGui's backend would set (and show) its cursor each frame
            {
                ImGuiIO &io = ImGui::GetIO();
                io.ConfigFlags = hide ? io.ConfigFlags | ImGuiConfigFlags_NoMouseCursorChange
                                      : io.ConfigFlags & ~ImGuiConfigFlags_NoMouseCursorChange;
            }
        }

        // the cursor held still in the window's middle while captured (motion only), free again after
        void applyCapture(bool on)
        {
            g_captured = on;
            g_capturedNow.store(on, std::memory_order_relaxed);
            if (on && g_window)
            {
                const NSRect content = toTopLeft([g_window contentRectForFrameRect:g_window.frame]);
                CGWarpMouseCursorPosition(CGPointMake(NSMidX(content), NSMidY(content)));
            }
            CGAssociateMouseAndMouseCursorPosition(on ? false : true);
            {
                std::lock_guard<std::mutex> lock(g_motionMutex);
                g_rawX = g_rawY = g_eventX = g_eventY = 0.0f;
            }
            applyCursor();
        }

        void noteWheel(NSEvent *e)
        {
            float y = static_cast<float>(e.scrollingDeltaY);
            if (e.directionInvertedFromDevice)
                y = -y; // the wheel's own direction, not natural scrolling's
            int notches = 0;
            if (e.hasPreciseScrollingDeltas) // a trackpad or Magic Mouse: points, a notch per 20
            {
                g_wheelAccum += y;
                notches = static_cast<int>(g_wheelAccum / 20.0f);
                g_wheelAccum -= static_cast<float>(notches) * 20.0f;
            }
            else if (y != 0.0f)
                notches = static_cast<int>(y > 0.0f ? std::ceil(y - 0.01f) : std::floor(y + 0.01f));
            if (notches != 0)
            {
                WheelPulses &p = g_wheel[notches > 0 ? 0 : 1];
                p.pending = std::min(8, p.pending + std::abs(notches));
            }
        }

        // ---- window placement ---------------------------------------------------------------------------------------
        NSScreen *findScreen(const WindowPlacement &p)
        {
            NSScreen *best = nil;
            int bestScore = 0;
            for (NSScreen *s in NSScreen.screens)
            {
                const NSRect b = toTopLeft(s.frame);
                const int score = (!p.display.empty() && p.display == s.localizedName.UTF8String ? 2 : 0) +
                                  (static_cast<int>(b.origin.x) == p.displayX && static_cast<int>(b.origin.y) == p.displayY ? 1 : 0);
                if (score > bestScore)
                {
                    best = s;
                    bestScore = score;
                }
            }
            return best;
        }

        // Puts the new (still hidden) window at the start placement, inside its screen's usable area (menu bar and Dock
        // left out) with the title bar on screen, so a changed resolution cannot strand it. False when the screen is gone.
        bool placeWindow(const WindowPlacement &p)
        {
            NSScreen *screen = findScreen(p);
            if (!screen)
                return false;
            const NSRect bounds = toTopLeft(screen.frame), usable = toTopLeft(screen.visibleFrame);
            const CGFloat titleBar = g_window.frame.size.height - [g_window contentRectForFrameRect:g_window.frame].size.height;
            const CGFloat w = std::clamp<CGFloat>(p.width, 160, std::max<CGFloat>(160, usable.size.width));
            const CGFloat h = std::clamp<CGFloat>(p.height, 120, std::max<CGFloat>(120, usable.size.height - titleBar));
            const CGFloat x = std::clamp<CGFloat>(bounds.origin.x + p.x, usable.origin.x,
                                                  std::max<CGFloat>(usable.origin.x, NSMaxX(usable) - w));
            const CGFloat y = std::clamp<CGFloat>(bounds.origin.y + p.y, usable.origin.y + titleBar,
                                                  std::max<CGFloat>(usable.origin.y + titleBar, NSMaxY(usable) - h));
            g_normalRect = NSMakeRect(x, y, w, h);
            [g_window setFrame:[g_window frameRectForContentRect:fromTopLeft(g_normalRect)] display:NO];
            g_maximized = p.maximized;
            return true;
        }

        bool currentPlacement(WindowPlacement &p)
        {
            if (g_normalRect.size.width <= 0 || g_normalRect.size.height <= 0)
                return false;
            const NSPoint centre = NSMakePoint(NSMidX(g_normalRect), NSMidY(g_normalRect));
            NSScreen *screen = nil;
            for (NSScreen *s in NSScreen.screens)
                if (NSPointInRect(centre, toTopLeft(s.frame)))
                    screen = s;
            if (!screen)
                screen = g_window.screen;
            if (!screen)
                return false;
            const NSRect b = toTopLeft(screen.frame);
            p.display = screen.localizedName.UTF8String ?: "";
            p.displayX = static_cast<int>(b.origin.x);
            p.displayY = static_cast<int>(b.origin.y);
            p.x = static_cast<int>(std::lround(g_normalRect.origin.x - b.origin.x));
            p.y = static_cast<int>(std::lround(g_normalRect.origin.y - b.origin.y));
            p.width = static_cast<int>(std::lround(g_normalRect.size.width));
            p.height = static_cast<int>(std::lround(g_normalRect.size.height));
            p.maximized = g_maximized;
            return true;
        }

        bool samePlacement(const WindowPlacement &a, const WindowPlacement &b)
        {
            return a.display == b.display && a.displayX == b.displayX && a.displayY == b.displayY && a.x == b.x &&
                   a.y == b.y && a.width == b.width && a.height == b.height && a.maximized == b.maximized;
        }

        // A move / resize / zoom: remember the restored area (a zoomed, minimized or full screen window keeps the one it
        // had before)
        void notePlacement()
        {
            if (!g_trackPlacement || !g_window)
                return;
            if (g_window.miniaturized || (g_window.styleMask & NSWindowStyleMaskFullScreen))
                return; // full screen keeps the window it came from (vcs.ini's window.* stay the windowed place)
            g_maximized = g_window.zoomed;
            if (!g_maximized)
                g_normalRect = toTopLeft([g_window contentRectForFrameRect:g_window.frame]);
            g_placementDirtyNs = nowNs();
        }

        void reportPlacement()
        {
            g_placementDirtyNs = 0;
            WindowPlacement p;
            if (!g_placementChanged || !currentPlacement(p) || samePlacement(p, g_reported))
                return;
            g_reported = p;
            g_placementChanged(p);
        }

        void windowCloseRequested() { g_quit = true; }
        void windowMovedOrResized() { notePlacement(); }
        void windowFocusLost()
        {
            if (g_captured) // Cmd+Tab: the cursor is free while the window is in the background
                applyCapture(false);
            g_eventKeys.fill(false); // the key ups go to the app in front now
        }
        void windowFullscreenChanged(bool on)
        {
            g_fullscreen = on;
            g_mouseMovedNs.store(nowNs(), std::memory_order_relaxed); // the cursor stays for a moment after the switch
            std::fprintf(stderr, "[platform] %s\n", on ? "full screen" : "windowed");
            if (!on)
                notePlacement();
        }

        // ---- sound --------------------------------------------------------------------------------------------------
        OSStatus audioRender(void *, AudioUnitRenderActionFlags *, const AudioTimeStamp *, UInt32, UInt32 frames,
                             AudioBufferList *data)
        {
            if (!data || !data->mNumberBuffers)
                return noErr;
            AudioBuffer &b = data->mBuffers[0];
            const uint32_t fit = std::min<uint32_t>(frames, b.mDataByteSize / 4u);
            if (g_audioFill && fit)
                g_audioFill(static_cast<int16_t *>(b.mData), fit);
            else
                std::memset(b.mData, 0, b.mDataByteSize);
            return noErr;
        }

        // ---- PNG ----------------------------------------------------------------------------------------------------
        uint32_t pngCrc32(uint32_t crc, const uint8_t *p, size_t n) // (not zlib's crc32)
        {
            static const auto table = [] {
                std::array<uint32_t, 256> t{};
                for (uint32_t i = 0; i < 256; ++i)
                {
                    uint32_t c = i;
                    for (int k = 0; k < 8; ++k)
                        c = (c & 1) ? 0xEDB88320u ^ (c >> 1) : c >> 1;
                    t[i] = c;
                }
                return t;
            }();
            crc = ~crc;
            while (n--)
                crc = table[(crc ^ *p++) & 0xFF] ^ (crc >> 8);
            return ~crc;
        }

        void put32(std::vector<uint8_t> &v, uint32_t x)
        {
            v.push_back(static_cast<uint8_t>(x >> 24));
            v.push_back(static_cast<uint8_t>(x >> 16));
            v.push_back(static_cast<uint8_t>(x >> 8));
            v.push_back(static_cast<uint8_t>(x));
        }

        void chunk(std::vector<uint8_t> &out, const char *type, const std::vector<uint8_t> &data)
        {
            put32(out, static_cast<uint32_t>(data.size()));
            const size_t start = out.size();
            out.insert(out.end(), type, type + 4);
            out.insert(out.end(), data.begin(), data.end());
            put32(out, pngCrc32(0, out.data() + start, out.size() - start));
        }

        // the application menu: Quit (Cmd+Q) and full screen (Ctrl+Cmd+F)
        void makeMenu(const char *title)
        {
            NSMenu *bar = [[NSMenu alloc] init];
            NSMenuItem *appItem = [[NSMenuItem alloc] init];
            [bar addItem:appItem];
            NSMenu *app = [[NSMenu alloc] init];
            NSString *name = title && *title ? [NSString stringWithUTF8String:title] : @"VCS";
            [app addItemWithTitle:[@"Hide " stringByAppendingString:name] action:@selector(hide:) keyEquivalent:@"h"];
            [app addItem:[NSMenuItem separatorItem]];
            [app addItemWithTitle:[@"Quit " stringByAppendingString:name] action:@selector(terminate:) keyEquivalent:@"q"];
            appItem.submenu = app;
            NSMenuItem *windowItem = [[NSMenuItem alloc] init];
            [bar addItem:windowItem];
            NSMenu *window = [[NSMenu alloc] initWithTitle:@"Window"];
            [window addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
            NSMenuItem *full = [window addItemWithTitle:@"Enter Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
            full.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagControl;
            windowItem.submenu = window;
            NSApp.mainMenu = bar;
            NSApp.windowsMenu = window;
        }
    }

    void setStartPlacement(const WindowPlacement &placement)
    {
        g_startPlacement = placement;
        g_hasStartPlacement = true;
    }

    void onPlacementChanged(PlacementChanged callback) { g_placementChanged = callback; }

    void setFullscreen(bool on)
    {
        if (!g_window || g_hiddenWindow)
        {
            g_fullscreen = on; // how the window opens
            return;
        }
        // macOS's own full screen (a Space of its own, the desktop's resolution): what SDL3 did here by default
        const bool now = (g_window.styleMask & NSWindowStyleMaskFullScreen) != 0;
        if (on != now)
            [g_window toggleFullScreen:nil]; // animated; the delegate notes the change (windowFullscreenChanged)
        g_fullscreen = on;
    }

    bool fullscreen() { return g_fullscreen; }

    bool init(const WindowDesc &desc)
    {
        @autoreleasepool
        {
            [NSApplication sharedApplication];
            g_hiddenWindow = desc.hidden;
            // a hidden run: no Dock icon, never in front
            [NSApp setActivationPolicy:desc.hidden ? NSApplicationActivationPolicyProhibited
                                                   : NSApplicationActivationPolicyRegular];
            // holding a key would open the accent picker (Dear ImGui's text input view interprets every key)
            [[NSUserDefaults standardUserDefaults] registerDefaults:@{@"ApplePressAndHoldEnabled" : @NO}];
            g_appDelegate = [[VcsAppDelegate alloc] init];
            NSApp.delegate = g_appDelegate;
            if (!desc.hidden)
                makeMenu(desc.title);
            [NSApp finishLaunching];
            NSWindow.allowsAutomaticWindowTabbing = NO;
            g_activity = [[NSProcessInfo processInfo]
                beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep | NSActivityLatencyCritical
                                  reason:@"game"];
            g_inputQueue = dispatch_queue_create_with_target(
                "vcs input", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0),
                nullptr);

            const NSRect frame = NSMakeRect(0, 0, desc.width, desc.height);
            g_window = [[NSWindow alloc] initWithContentRect:frame
                                                   styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                             NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
            if (!g_window)
            {
                std::fprintf(stderr, "[platform] no window\n");
                return false;
            }
            g_window.releasedWhenClosed = NO;
            g_window.title = [NSString stringWithUTF8String:desc.title ? desc.title : ""];
            g_window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
            g_window.acceptsMouseMovedEvents = YES;
            g_window.backgroundColor = NSColor.blackColor;
            g_windowDelegate = [[VcsWindowDelegate alloc] init];
            g_window.delegate = g_windowDelegate;
            g_view = [[VcsMetalView alloc] initWithFrame:frame];
            g_window.contentView = g_view;
            [g_window makeFirstResponder:g_view];
            g_view.layer.contentsScale = g_window.backingScaleFactor;

            if (!desc.hidden)
            {
                g_trackPlacement = true;
                const bool placed = g_hasStartPlacement && placeWindow(g_startPlacement);
                if (g_hasStartPlacement && !placed)
                    std::fprintf(stderr, "[platform] monitor '%s' not found: window at the default place\n",
                                 g_startPlacement.display.c_str());
                if (!placed)
                    [g_window center];
                g_mouseMovedNs.store(nowNs(), std::memory_order_relaxed);
                // PS2X_WINDOW_ON_TOP=1 (tools/latency.py): above every other window, so macOS presents its frames - a
                // fully covered window gets none, and no presentation times
                if (const char *top = std::getenv("PS2X_WINDOW_ON_TOP"); top && top[0] == '1')
                    g_window.level = NSFloatingWindowLevel;
                [g_window makeKeyAndOrderFront:nil];
                [NSApp activate];
                if (placed && g_startPlacement.maximized && !g_window.zoomed)
                    [g_window zoom:nil];
                if (!placed)
                    notePlacement();
                g_maximized = g_window.zoomed;
                currentPlacement(g_reported);
                g_placementDirtyNs = 0;
                if (g_fullscreen) // on the screen the window was placed on; leaving it restores that place
                    [g_window toggleFullScreen:nil];
            }

            // input devices: what is there now, and what comes and goes (the notifications arrive on the main thread,
            // in pumpEvents)
            NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
            g_observers = [NSMutableArray array];
            [g_observers addObject:[nc addObserverForName:GCControllerDidConnectNotification object:nil queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *) { pickController(); }]];
            [g_observers addObject:[nc addObserverForName:GCControllerDidDisconnectNotification object:nil queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *n) {
                          if (n.object == g_controller)
                          {
                              std::fprintf(stderr, "[platform] gamepad gone: %s\n", g_padName.c_str());
                              useController(nil);
                          }
                          pickController();
                        }]];
            [g_observers addObject:[nc addObserverForName:GCMouseDidConnectNotification object:nil queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *n) { watchMouse(n.object); }]];
            for (GCMouse *m in GCMouse.mice)
                watchMouse(m);
            pickController();

            IMGUI_CHECKVERSION();
            ImGui::CreateContext();
            ImGui::GetIO().IniFilename = nullptr;
            ImGui::StyleColorsDark();
            g_imgui = ImGui_ImplOSX_Init(g_view);
            if (!g_imgui)
                std::fprintf(stderr, "[platform] Dear ImGui input backend failed\n");
            std::fprintf(stderr, "[platform] macOS: AppKit window%s, mouse motion %s\n", desc.hidden ? " (hidden)" : "",
                         rawMouseAllowed() ? "raw (GCMouse)" : "from events (VCS_MOUSE_RAW=0)");
        }
        return true;
    }

    void shutdown()
    {
        if (!g_window)
            return;
        @autoreleasepool
        {
            if (g_placementDirtyNs)
                reportPlacement();
            g_trackPlacement = false;
            audioClose();
            if (g_captured)
                applyCapture(false);
            if (g_cursorHidden)
            {
                [NSCursor unhide];
                g_cursorHidden = false;
            }
            if (g_imgui)
            {
                ImGui_ImplOSX_Shutdown();
                g_imgui = false;
            }
            if (ImGui::GetCurrentContext())
                ImGui::DestroyContext();
            useController(nil);
            for (GCMouse *m in GCMouse.mice)
                m.mouseInput.mouseMovedHandler = nil;
            for (id<NSObject> o in g_observers)
                [NSNotificationCenter.defaultCenter removeObserver:o];
            g_observers = nil;
            vsync::stop();
            g_vsyncStarted = false;
            g_window.delegate = nil;
            [g_window orderOut:nil];
            [g_window close];
            g_window = nil;
            g_view = nil;
            if (g_activity)
                [[NSProcessInfo processInfo] endActivity:g_activity];
            g_activity = nil;
        }
    }

    bool ready() { return g_window != nil; }

    bool windowHidden() { return g_hiddenWindow; }

    void *metalLayer()
    {
        if (!g_view)
            return nullptr;
        // the display's refresh, for display-locked pacing
        if (!g_vsyncStarted && !g_hiddenWindow)
        {
            vsync::start((__bridge void *)g_view);
            g_vsyncStarted = true;
        }
        return (__bridge void *)g_view.layer;
    }

    namespace
    {
        // a key's went-down edge: kept by refreshes between frames, reported (with the kept ones) at a frame start
        void noteEdge(int k, bool edge, bool frameStart)
        {
            if (!frameStart)
            {
                g_edgesPending[k] = g_edgesPending[k] || edge;
                return;
            }
            g_keysPressed[k] = edge || g_edgesPending[k];
            g_edgesPending[k] = false;
        }

        // one event, before AppKit (and Dear ImGui's monitor) see it: the key state, wheel, motion
        void noteEvent(NSEvent *e)
        {
            const bool ours = e.window == g_window;
            switch (e.type)
            {
            case NSEventTypeKeyDown:
            case NSEventTypeKeyUp:
                if (ours)
                    if (const int k = keyFor(e.keyCode))
                        g_eventKeys[k] = e.type == NSEventTypeKeyDown;
                break;
            case NSEventTypeFlagsChanged:
                if (!ours)
                    break;
                if (e.keyCode == kVK_CapsLock)
                    g_capsPulse = true;
                else if (const int k = keyFor(e.keyCode))
                    g_eventKeys[k] = modifierDown(e.keyCode, e.modifierFlags);
                break;
            case NSEventTypeMouseMoved:
            case NSEventTypeLeftMouseDragged:
            case NSEventTypeRightMouseDragged:
            case NSEventTypeOtherMouseDragged:
                g_mouseMovedNs.store(nowNs(), std::memory_order_relaxed);
                if (g_captured)
                {
                    std::lock_guard<std::mutex> lock(g_motionMutex);
                    g_eventX += static_cast<float>(e.deltaX);
                    g_eventY += static_cast<float>(e.deltaY); // y down, as the motion's
                    g_eventSum += std::hypot(e.deltaX, e.deltaY);
                }
                break;
            case NSEventTypeLeftMouseDown:
            case NSEventTypeRightMouseDown:
            case NSEventTypeOtherMouseDown:
                g_mouseMovedNs.store(nowNs(), std::memory_order_relaxed);
                break;
            case NSEventTypeScrollWheel:
                if (ours)
                    noteWheel(e);
                break;
            default:
                break;
            }
        }
    }

    void pumpEvents(bool frameStart)
    {
        @autoreleasepool
        {
            while (NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny
                                                   untilDate:[NSDate distantPast]
                                                      inMode:NSDefaultRunLoopMode
                                                     dequeue:YES])
            {
                noteEvent(e);
                [NSApp sendEvent:e];
            }
            [NSApp updateWindows];
            // reported once it has settled (a drag sends a stream of moves), so a killed process still keeps it
            if (g_placementDirtyNs && nowNs() - g_placementDirtyNs >= kPlacementSettleNs)
                reportPlacement();

            const bool focused = windowFocused();
            std::array<bool, KEY_COUNT> now{};
            if (focused)
                now = g_eventKeys;
            now[KEY_CAPS_LOCK] = focused && g_capsPulse && !g_keysPrev[KEY_CAPS_LOCK];
            g_capsPulse = g_capsPulse && !now[KEY_CAPS_LOCK];
            for (int k = 0; k < KEY_COUNT; ++k)
            {
                if (k >= KEY_MOUSE_LEFT && k <= KEY_WHEEL_DOWN)
                    continue; // below
                noteEdge(k, now[k] && !g_keysPrev[k], frameStart);
                g_keysPrev[k] = now[k];
                g_keys[k].store(now[k], std::memory_order_relaxed);
            }

            // the cursor over the window's content, in drawable pixels; the buttons while it is (or captured)
            bool over = false;
            if (g_window && !g_hiddenWindow && g_window.visible)
            {
                // NSEvent.mouseLocation and the conversion are arithmetic on shared state; the window's own queries
                // (mouseLocationOutsideOfEventStream, windowNumberAtPoint) ask the window server and waited up to 8 ms
                // on some frames. Over the window = inside its content while it has the focus (in front).
                const NSPoint p = [g_view convertPoint:[g_window convertPointFromScreen:NSEvent.mouseLocation] fromView:nil];
                const NSRect bounds = g_view.bounds;
                const bool inside = NSPointInRect(p, bounds) && focused;
                const CGFloat scale = g_window.backingScaleFactor;
                g_mouseX.store(static_cast<float>(p.x * scale), std::memory_order_relaxed);
                g_mouseY.store(static_cast<float>((bounds.size.height - p.y) * scale), std::memory_order_relaxed);
                over = inside && !g_captured;
            }
            g_mouseOver.store(over, std::memory_order_relaxed);
            const NSUInteger buttons = focused && (over || g_captured) ? NSEvent.pressedMouseButtons : 0;
            g_mouse[MOUSE_LEFT].store((buttons & 1u) != 0, std::memory_order_relaxed);
            g_mouse[MOUSE_RIGHT].store((buttons & 2u) != 0, std::memory_order_relaxed);
            g_mouse[MOUSE_MIDDLE].store((buttons & 4u) != 0, std::memory_order_relaxed);
            std::array<bool, KEY_WHEEL_DOWN + 1> pseudo{}; // the mouse buttons and wheel notches as keys
            pseudo[KEY_MOUSE_LEFT] = (buttons & 1u) != 0;
            pseudo[KEY_MOUSE_RIGHT] = (buttons & 2u) != 0;
            pseudo[KEY_MOUSE_MIDDLE] = (buttons & 4u) != 0;
            pseudo[KEY_MOUSE_X1] = (buttons & 8u) != 0;
            pseudo[KEY_MOUSE_X2] = (buttons & 16u) != 0;
            const uint64_t tNs = nowNs();
            for (int w = 0; w < 2; ++w)
            {
                WheelPulses &p = g_wheel[w];
                if (tNs >= p.phaseEndNs)
                {
                    if (p.down) // an up half before the next notch, so each one is a press of its own
                    {
                        p.down = false;
                        p.phaseEndNs = tNs + kWheelHalfNs;
                    }
                    else if (p.pending > 0)
                    {
                        --p.pending;
                        p.down = true;
                        p.phaseEndNs = tNs + kWheelHalfNs;
                    }
                }
                pseudo[w == 0 ? KEY_WHEEL_UP : KEY_WHEEL_DOWN] = p.down;
            }
            for (int k = KEY_MOUSE_LEFT; k <= KEY_WHEEL_DOWN; ++k)
            {
                noteEdge(k, pseudo[k] && !g_keysPrev[k], frameStart);
                g_keysPrev[k] = pseudo[k];
                g_keys[k].store(pseudo[k], std::memory_order_relaxed);
            }
            snapshotGamepad();

            // capture follows the wish while the window has the focus (it was let go on focus loss)
            const bool capture = g_wantCapture && focused;
            if (capture != g_captured && g_window)
                applyCapture(capture);

            // vibration: sent on a change (a CoreHaptics player holds it until changed)
            const uint32_t rumble = g_rumbleWanted.load(std::memory_order_relaxed);
            if (g_controller && rumble != g_rumbleSent)
            {
                applyRumble(rumble);
                g_rumbleSent = rumble;
            }

            // VCS_MOUSE_LOG=1: the two sources' distance over 10 s of captured motion (calibrating the sensitivity)
            static const bool mouseLog = std::getenv("VCS_MOUSE_LOG") != nullptr;
            static uint64_t mouseLogNs = 0;
            if (mouseLog && tNs - mouseLogNs > 10000000000ull)
            {
                mouseLogNs = tNs;
                std::lock_guard<std::mutex> lock(g_motionMutex);
                if (g_rawSum > 0.0 || g_eventSum > 0.0)
                    std::fprintf(stderr, "[platform] mouse: raw %.0f counts, events %.0f points (ratio %.3f)\n", g_rawSum,
                                 g_eventSum, g_eventSum > 0.0 ? g_rawSum / g_eventSum : 0.0);
                g_rawSum = g_eventSum = 0.0;
            }
            g_snapshotNs.store(steadyNowNs(), std::memory_order_release);
        }
    }

    int64_t inputSnapshotNs() { return g_snapshotNs.load(std::memory_order_acquire); }

    bool quitRequested() { return g_quit; }

    void beginFrame()
    {
        // full screen: the cursor hides while the mouse is still
        g_idleCursorHidden = g_fullscreen && !g_hiddenWindow &&
                             nowNs() - g_mouseMovedNs.load(std::memory_order_relaxed) > kCursorIdleNs;
        applyCursor();
        if (!g_imgui)
            return;
        ImGui_ImplOSX_NewFrame(g_view);
        ImGui::NewFrame();
    }

    void endUiFrame()
    {
        if (g_imgui)
            ImGui::Render();
    }

    void setFrameRate(double hz)
    {
        g_framePeriodNs.store(static_cast<uint64_t>(1e9 / std::clamp(hz, 24.0, 1000.0)), std::memory_order_relaxed);
    }

    double displayRefreshHz()
    {
        NSScreen *screen = g_window && g_window.screen ? g_window.screen : NSScreen.mainScreen;
        const NSInteger fps = screen ? screen.maximumFramesPerSecond : 0;
        return fps > 1 ? static_cast<double>(fps) : 60.0;
    }

    void delayPrecise(uint64_t ns)
    {
        // the kernel's deadline timer to 1 ms before, then a spin: a timer wake alone can come late by more than the
        // frame pacer's margin (measured: a refresh more on 5% of frames at 120 Hz). As SDL_DelayPrecise did.
        static const mach_timebase_info_data_t tb = [] {
            mach_timebase_info_data_t t{};
            mach_timebase_info(&t);
            return t;
        }();
        auto toTicks = [](uint64_t n) { return static_cast<uint64_t>((static_cast<__uint128_t>(n) * tb.denom) / tb.numer); };
        static const uint64_t spinNs = [] {
            const char *e = std::getenv("PS2X_SLEEP_SPIN_US");
            return static_cast<uint64_t>(e && *e ? std::atoll(e) : 1000ll) * 1000ull;
        }();
        const uint64_t deadline = mach_absolute_time() + toTicks(ns);
        if (ns > spinNs)
            mach_wait_until(deadline - toTicks(spinNs));
        while (mach_absolute_time() < deadline)
            __builtin_arm_yield();
    }

    namespace
    {
        // Sleeps until `startNs` (steady_clock), calling the frame lead's callback `leadNs` before it when that is still
        // ahead (waitNextFrame's contract)
        void sleepUntilFrameStart(int64_t startNs)
        {
            const int64_t now = steadyNowNs();
            g_leadRan = false;
            g_slept = false;
            if (startNs <= now)
                return;
            g_slept = true;
            const int64_t lead = static_cast<int64_t>(g_leadNs);
            if (g_atLead && lead > 0 && startNs - lead > now)
            {
                delayPrecise(static_cast<uint64_t>(startNs - lead - now));
                g_atLead();
                g_leadRan = true;
            }
            const int64_t after = steadyNowNs();
            if (startNs > after)
                delayPrecise(static_cast<uint64_t>(startNs - after));
        }

        // Display-locked pacing (docs/PERFORMANCE.md 34): the host frame for the refresh `interval` refreshes after the
        // last one's, started its render budget before it. False when the display's refresh isn't known (the timer).
        bool waitForDisplay(uint64_t framePeriodNs)
        {
            static const bool allowed = [] {
                const char *e = std::getenv("VCS_DISPLAY_LINK");
                return !(e && e[0] == '0');
            }();
            int64_t refresh = 0, period = 0;
            if (!allowed || !g_displayPaced || g_hiddenWindow || !vsync::latest(refresh, period))
            {
                g_lastTargetNs = 0;
                return false;
            }
            // whole refreshes per host frame: a 60 cap on a 120 Hz display shows each frame for two
            const int64_t interval = std::max<int64_t>(1, (static_cast<int64_t>(framePeriodNs) + period / 2) / period);
            const int64_t now = steadyNowNs();
            int64_t target = g_lastTargetNs ? g_lastTargetNs + interval * period : refresh + period;
            target = refresh + ((target - refresh + period / 2) / period) * period; // on the display's grid
            // a frame that can no longer make its refresh goes to the next one (late, not queued behind another)
            while (target - g_renderBudgetNs < now)
                target += period;
            // never far ahead: the display link's phase moved (another display, a mode change)
            if (target - now > g_renderBudgetNs + 2 * interval * period)
                target = refresh + ((now + g_renderBudgetNs - refresh) / period + 1) * period;
            g_lastTargetNs = target;
            g_presentTargetNs = target;
            sleepUntilFrameStart(target - g_renderBudgetNs);
            return true;
        }
    }

    void setDisplayPaced(bool on) { g_displayPaced = on; }

    void setRenderBudget(int64_t ns) { g_renderBudgetNs = std::clamp<int64_t>(ns, 2000000, 100000000); }

    int64_t presentTargetNs() { return g_presentTargetNs; }

    void waitNextFrame()
    {
        // 60 host frames per second by default; setFrameRate changes it
        const uint64_t kPeriodNs = g_framePeriodNs.load(std::memory_order_relaxed);
        const bool byDisplay = waitForDisplay(kPeriodNs);
        if (byDisplay != g_pacingByDisplay || !g_pacingReported)
        {
            g_pacingReported = true;
            g_pacingByDisplay = byDisplay;
            std::fprintf(stderr, "[platform] host frames paced by %s\n", byDisplay ? "the display's refresh" : "the timer");
        }
        if (byDisplay)
        {
            g_nextFrameNs = 0;
            return;
        }
        g_presentTargetNs = 0;
        const uint64_t now = nowNs();
        g_nextFrameNs = g_nextFrameNs ? g_nextFrameNs + kPeriodNs : now + kPeriodNs;
        if (g_nextFrameNs < now)
        {
            g_nextFrameNs = now; // fell behind: don't try to catch up
            g_leadRan = false;
            g_slept = false;
            return;
        }
        // the frame lead: wake early for its call, then sleep the rest (none when its time has passed)
        const uint64_t lead = std::min(g_leadNs, kPeriodNs);
        const uint64_t savedLead = g_leadNs;
        g_leadNs = lead;
        sleepUntilFrameStart(static_cast<int64_t>(g_nextFrameNs));
        g_leadNs = savedLead;
    }

    void setFrameLead(uint64_t leadNs, FrameLead atLead)
    {
        g_leadNs = leadNs;
        g_atLead = atLead;
    }

    bool frameLeadRan() { return g_leadRan; }

    bool frameSlept() { return g_slept; }

    void windowSize(int &width, int &height)
    {
        width = height = 0;
        if (!g_view)
            return;
        const NSRect px = [g_view convertRectToBacking:g_view.bounds];
        width = static_cast<int>(std::lround(px.size.width));
        height = static_cast<int>(std::lround(px.size.height));
    }

    bool windowFocused() { return g_window && !g_hiddenWindow && g_window.keyWindow && NSApp.active; }

    bool keyDown(int key) { return key >= 0 && key < KEY_COUNT && g_keys[key].load(std::memory_order_relaxed); }
    bool keyPressed(int key) { return key >= 0 && key < KEY_COUNT && g_keysPressed[key]; }
    bool mouseDown(MouseButton button) { return g_mouse[button].load(std::memory_order_relaxed); }
    bool mousePosition(float &x, float &y)
    {
        x = g_mouseX.load(std::memory_order_relaxed);
        y = g_mouseY.load(std::memory_order_relaxed);
        return g_mouseOver.load(std::memory_order_relaxed);
    }
    bool gamepadConnected() { return g_padConnected.load(std::memory_order_relaxed); }
    bool gamepadButton(GamepadButton button) { return g_padButtons[button].load(std::memory_order_relaxed); }
    float gamepadAxis(GamepadAxis axis) { return g_padAxes[axis].load(std::memory_order_relaxed); }

    GamepadFamily gamepadFamily() { return static_cast<GamepadFamily>(g_padFamily.load(std::memory_order_relaxed)); }

    const char *gamepadName() { return g_padName.c_str(); }

    void gamepadRumble(float low, float high)
    {
        auto level = [](float v) { return static_cast<uint32_t>(std::clamp(v, 0.0f, 1.0f) * 65535.0f + 0.5f); };
        g_rumbleWanted.store(level(low) << 16 | level(high), std::memory_order_relaxed);
    }

    void setMouseCaptured(bool on) { g_wantCapture = on && !g_hiddenWindow; }
    bool mouseCaptured() { return g_captured; }

    void takeMouseMotion(float &dx, float &dy)
    {
        // GCMouse's raw counts while it reports (a mouse, the trackpad); the events' deltas otherwise
        static const float rawScale = [] {
            const char *e = std::getenv("VCS_MOUSE_RAW_SCALE");
            const float s = e && *e ? static_cast<float>(std::atof(e)) : 1.0f;
            return s > 0.0f ? s : 1.0f;
        }();
        std::lock_guard<std::mutex> lock(g_motionMutex);
        const bool raw = rawMouseAllowed() && g_rawLastNs && nowNs() - g_rawLastNs < 500000000ull;
        dx = raw ? g_rawX * rawScale : g_eventX;
        dy = raw ? g_rawY * rawScale : g_eventY;
        g_rawX = g_rawY = g_eventX = g_eventY = 0.0f;
    }

    const char *keyName(int key)
    {
        static thread_local char buffer[16];
        if ((key >= KEY_A && key <= KEY_Z) || (key >= KEY_ZERO && key <= KEY_NINE))
            return (buffer[0] = static_cast<char>(key), buffer[1] = 0, buffer);
        if (key >= KEY_F1 && key <= KEY_F12)
            return (std::snprintf(buffer, sizeof(buffer), "F%d", key - KEY_F1 + 1), buffer);
        if (key >= KEY_KP_0 && key <= KEY_KP_9)
            return (std::snprintf(buffer, sizeof(buffer), "Keypad %d", key - KEY_KP_0), buffer);
        switch (key)
        {
        case KEY_SPACE: return "Space";
        case KEY_GRAVE: return "`";
        case KEY_MINUS: return "-";
        case KEY_EQUAL: return "=";
        case KEY_LEFT_BRACKET: return "[";
        case KEY_RIGHT_BRACKET: return "]";
        case KEY_BACKSLASH: return "\\";
        case KEY_SEMICOLON: return ";";
        case KEY_APOSTROPHE: return "'";
        case KEY_COMMA: return ",";
        case KEY_PERIOD: return ".";
        case KEY_SLASH: return "/";
        case KEY_ESCAPE: return "Escape";
        case KEY_ENTER: return "Enter";
        case KEY_TAB: return "Tab";
        case KEY_BACKSPACE: return "Backspace";
        case KEY_INSERT: return "Insert";
        case KEY_DELETE: return "Delete";
        case KEY_RIGHT: return "Right";
        case KEY_LEFT: return "Left";
        case KEY_DOWN: return "Down";
        case KEY_UP: return "Up";
        case KEY_HOME: return "Home";
        case KEY_END: return "End";
        case KEY_PAGE_UP: return "Page Up";
        case KEY_PAGE_DOWN: return "Page Down";
        case KEY_CAPS_LOCK: return "Caps Lock";
        case KEY_KP_DECIMAL: return "Keypad .";
        case KEY_KP_DIVIDE: return "Keypad /";
        case KEY_KP_MULTIPLY: return "Keypad *";
        case KEY_KP_SUBTRACT: return "Keypad -";
        case KEY_KP_ADD: return "Keypad +";
        case KEY_KP_ENTER: return "Keypad Enter";
        case KEY_LEFT_SHIFT: return "Shift"; // control bindings take either side (game/vcs_input.cpp)
        case KEY_LEFT_CONTROL: return "Ctrl";
        case KEY_LEFT_ALT: return "Alt";
        case KEY_RIGHT_SHIFT: return "Right Shift";
        case KEY_RIGHT_CONTROL: return "Right Ctrl";
        case KEY_RIGHT_ALT: return "Right Alt";
        case KEY_MOUSE_LEFT: return "Left mouse";
        case KEY_MOUSE_RIGHT: return "Right mouse";
        case KEY_MOUSE_MIDDLE: return "Middle mouse";
        case KEY_MOUSE_X1: return "Mouse 4";
        case KEY_MOUSE_X2: return "Mouse 5";
        case KEY_WHEEL_UP: return "Wheel up";
        case KEY_WHEEL_DOWN: return "Wheel down";
        default: return "?";
        }
    }

    bool audioAvailable()
    {
        AudioObjectPropertyAddress addr{kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal,
                                        kAudioObjectPropertyElementMain};
        AudioDeviceID device = kAudioObjectUnknown;
        UInt32 size = sizeof(device);
        return AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, nullptr, &size, &device) == noErr &&
               device != kAudioObjectUnknown;
    }

    bool audioOpen(uint32_t rate, uint32_t bufferFrames, AudioFill fill)
    {
        if (g_audioUnit || !audioAvailable())
            return false;
        // the default output unit follows the system's output device; it converts our format to the device's
        AudioComponentDescription desc{kAudioUnitType_Output, kAudioUnitSubType_DefaultOutput, kAudioUnitManufacturer_Apple, 0, 0};
        AudioComponent component = AudioComponentFindNext(nullptr, &desc);
        if (!component || AudioComponentInstanceNew(component, &g_audioUnit) != noErr)
        {
            std::fprintf(stderr, "[platform] audio: no output unit\n");
            g_audioUnit = nullptr;
            return false;
        }
        AudioStreamBasicDescription format{};
        format.mSampleRate = rate;
        format.mFormatID = kAudioFormatLinearPCM;
        format.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
        format.mChannelsPerFrame = 2;
        format.mBitsPerChannel = 16;
        format.mBytesPerFrame = 4;
        format.mFramesPerPacket = 1;
        format.mBytesPerPacket = 4;
        AURenderCallbackStruct callback{audioRender, nullptr};
        g_audioFill = fill;
        OSStatus status = AudioUnitSetProperty(g_audioUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                               &format, sizeof(format));
        if (status == noErr)
            status = AudioUnitSetProperty(g_audioUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                          &callback, sizeof(callback));
        // the device's buffer, as SDL's sample-frames hint set it (the sound's own latency is ps2_audio_out's)
        UInt32 frames = bufferFrames;
        AudioUnitSetProperty(g_audioUnit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames,
                             sizeof(frames));
        if (status == noErr)
            status = AudioUnitInitialize(g_audioUnit);
        if (status == noErr)
            status = AudioOutputUnitStart(g_audioUnit);
        if (status != noErr)
        {
            std::fprintf(stderr, "[platform] audio device: error %d\n", static_cast<int>(status));
            AudioComponentInstanceDispose(g_audioUnit);
            g_audioUnit = nullptr;
            return false;
        }
        UInt32 got = 0, size = sizeof(got);
        AudioUnitGetProperty(g_audioUnit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &got, &size);
        std::fprintf(stderr, "[platform] audio: %u Hz stereo, the device's buffer %u frames\n", rate, static_cast<unsigned>(got));
        return true;
    }

    void audioClose()
    {
        if (!g_audioUnit)
            return;
        AudioOutputUnitStop(g_audioUnit);
        AudioUnitUninitialize(g_audioUnit);
        AudioComponentInstanceDispose(g_audioUnit);
        g_audioUnit = nullptr;
    }

    bool writePng(const char *path, const uint8_t *rgb, int width, int height)
    {
        // Each row with the PNG filter (none / sub / up / paeth) whose bytes sum smallest as signed values - the
        // usual heuristic - then deflate (deflate.cpp). A 1080p screenshot was 6.2 MB with stored blocks.
        const size_t stride = static_cast<size_t>(width) * 3u;
        std::vector<uint8_t> raw(static_cast<size_t>(height) * (stride + 1u));
        std::vector<uint8_t> trial(stride);
        for (int y = 0; y < height; ++y)
        {
            const uint8_t *row = rgb + static_cast<size_t>(y) * stride;
            const uint8_t *above = y ? row - stride : nullptr;
            uint8_t *out = raw.data() + static_cast<size_t>(y) * (stride + 1u);
            uint64_t best = ~0ull;
            for (uint8_t filter = 0; filter < 5; ++filter)
            {
                if (filter == 3)
                    continue; // average: rarely better here
                uint64_t cost = 0;
                for (size_t i = 0; i < stride; ++i)
                {
                    const int a = i >= 3 ? row[i - 3] : 0, b = above ? above[i] : 0, c = (i >= 3 && above) ? above[i - 3] : 0;
                    int predicted = 0;
                    if (filter == 1)
                        predicted = a;
                    else if (filter == 2)
                        predicted = b;
                    else if (filter == 4)
                    {
                        const int p = a + b - c, pa = std::abs(p - a), pb = std::abs(p - b), pc = std::abs(p - c);
                        predicted = (pa <= pb && pa <= pc) ? a : (pb <= pc ? b : c);
                    }
                    trial[i] = static_cast<uint8_t>(row[i] - predicted);
                    cost += static_cast<uint64_t>(std::abs(static_cast<int8_t>(trial[i])));
                }
                if (cost < best)
                {
                    best = cost;
                    out[0] = filter;
                    std::memcpy(out + 1, trial.data(), stride);
                }
            }
        }
        const std::vector<uint8_t> z = zlibCompress(raw.data(), raw.size()); // deflate.cpp (no zlib library)

        std::vector<uint8_t> png = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'};
        std::vector<uint8_t> ihdr;
        put32(ihdr, static_cast<uint32_t>(width));
        put32(ihdr, static_cast<uint32_t>(height));
        ihdr.insert(ihdr.end(), {8, 2, 0, 0, 0}); // 8-bit RGB
        chunk(png, "IHDR", ihdr);
        chunk(png, "IDAT", z);
        chunk(png, "IEND", {});
        FILE *f = std::fopen(path, "wb");
        if (!f)
            return false;
        const bool ok = std::fwrite(png.data(), 1, png.size(), f) == png.size();
        return std::fclose(f) == 0 && ok;
    }
}
