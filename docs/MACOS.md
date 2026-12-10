# macOS

The platform of this port: **Apple Silicon Macs only** (M1 and newer), **macOS 26 or newer**. Since 2026-12-08 the
repository is a hard fork of the Windows / Linux / macOS project with the other platforms' code removed (DECISIONS.md
2026-12-08; the macOS port itself: 2026-11-12). The game and the launcher draw with **Metal** (`src/rhi/metal`). Intel
Macs are not supported.

## Building

```
python3 tools/build.py --check-deps                    # the Command Line Tools there?
python3 tools/build.py --recompile "<your disc>.iso"   # disc -> generated C++ -> build/vcs
python3 tools/build.py --quick                         # day-to-day rebuilds (no LTO)
python3 tools/build.py --launcher                      # VCSLauncher.app in the repository root
python3 tools/run.py 0 play                            # play (window; build/run/play.log)
```

The only thing to install is **Apple's Command Line Tools** (`xcode-select --install`, or Xcode): Apple clang 17+
(LLVM 19: `preserve_none`, checked by CMake), Apple's linker (ld64), `make`, `git` and `python3`. Everything else is
fetched or built by the build itself, pinned, and bundled by `tools/deps.py --platform macos` for offline builds.
Xcode itself is never needed (checked 2026-11-14 on a Mac with both: `DEVELOPER_DIR=/Library/Developer/CommandLineTools`,
`PATH` without Homebrew, `/usr/bin/python3`, a fresh `VCS_BUILD_DIR` - the shader tools, FFmpeg, the game and the
launcher all built with the Command Line Tools' clang 21 and SDK, no Xcode path in the build files, the game ran 30 s
on Metal and the launcher passed its self-test; the Metal shaders are compiled by macOS at start, not by Xcode's
`metal`). That Mac's CMake / Ninja were still Homebrew's, found by their usual folder, so the download of them wasn't
part of that check:

| What | How |
|---|---|
| CMake, Ninja | any on PATH (Homebrew's, CMake.app), else Kitware's universal tarball / Ninja's mac zip into `build/build-tools` |
| Shader compilers | none since 2026-12-09: the hand-written MSL (`src/render/shaders/*.metal`) is the source, compiled by the Metal device at run time; `tools/shaders.py check` compiles it on this Mac's device at build time when it changed |
| Dear ImGui, sse2neon | FetchContent (SDL3 went on 2026-12-09: the platform layer is AppKit / GameController / CoreAudio) |

- **The compiler is Apple's clang only** (`toolchain.macos_compiler_defines`: `xcrun -f clang`). Homebrew's LLVM is
  never taken: its bitcode can't go through Apple's linker for ThinLTO.
- **Flags** (`ps2xRuntime/cmake/ReleaseMode.cmake`): `PS2X_CPU=ARM64` = `-mcpu=apple-m1`; `-ffp-contract=off` and
  `-fno-strict-aliasing` in **every** configuration (arm64 always has FMA; the PS2 rounds a multiply-add twice);
  ThinLTO through ld64 (`-cache_path_lto`, `-object_path_lto`). The deployment target is macOS 26
  (`toolchain.MACOS_DEPLOYMENT_TARGET`; a build tree set up for another is set up again).
- **The SSE code**: the generated C++ is the same as on x86. Its SSE intrinsics run through sse2neon
  (`USE_SSE2NEON`, `third_party/PS2Recomp/CMakeLists.txt`) with `SSE2NEON_PRECISE_MINMAX / DIV / SQRT / DP`: PS2
  floats with an all-ones exponent are NaN on the host and go through `minps` / `maxps`, whose NaN rule the precise
  path keeps. The rounding mode is FPCR instead of MXCSR (`ps2x::fpControl`, `runtime/ps2_host_std.h`).
- The game is `build/vcs`, its settings `build/vcs.ini`. Saves and caches go to
  `~/Library/Application Support/VCSRecomp`; `VCS_DATA_DIR` works as everywhere.

## Running

- The renderer is Metal (`[present] Metal on Apple M1` in the log; `[rhi] graphics cards, fastest first:` lists the
  GPU). `VCS_RHI=null` draws nothing (the CPU side alone). The window is a Retina window: it draws at the screen's own
  pixels.
- **Shaders** are hand-written MSL since 2026-12-09 (`src/render/shaders`: `gs_draw.metal`, `gs_util.metal`,
  `present.metal`, `ui.metal`), one library per file compiled by the OS at run time with fast math off
  (`MTLMathModeSafe`) - the Command Line Tools have no Metal compiler. The GS pixel shader is one function specialised by
  function constants (sample mode 0-6, dual source, shader depth: 28 specialisations, made as draws need them) where
  there were 28 files. A first start after a shader change compiles for ~92 ms (M5), during loading; after that macOS's
  own shader cache has them (5 ms a start).
- **Vertical sync is on by default** on macOS (Display > Vertical sync; DECISIONS.md 2026-11-13); the log says
  `[rhi] metal: vertical sync on|off`.
- **Hidden test runs** (`PS2X_HIDDEN=1`) draw into an offscreen back buffer, as with Vulkan.
- **Threads**: macOS gives a `std::thread` 512 KB of stack. The game thread, the render worker and the GS stage are
  `ps2x::Thread`s with 16 MB, and ask for QoS user-interactive (performance cores).

## The platform layer (no SDL since 2026-12-09)

`src/platform/platform_macos.mm` implements `platform.h` with Apple's frameworks only (DECISIONS.md 2026-12-09):

| Part | How |
|---|---|
| Window | an `NSWindow` whose content view's backing layer is the `CAMetalLayer` (`metalLayer()`), at the screen's own pixels; placement in vcs.ini's `window.*` in the same top-left desktop coordinates SDL used; macOS's own full screen (a Space of its own, the green button and Ctrl+Cmd+F too - `fullscreen()` reports what the window is); a menu with Hide, Quit (Cmd+Q: the runtime's own shutdown) and Minimize. Hidden test runs: no Dock icon, never shown |
| Events | `pumpEvents` drains `nextEventMatchingMask` and reads each event before `sendEvent` (Dear ImGui's monitor sees them there). Nothing in it may ask the window server and wait: the cursor comes from `NSEvent.mouseLocation`, converted (the window's `mouseLocationOutsideOfEventStream` / `windowNumberAtPoint` waited up to 8 ms on some frames - measured with the pump timed) |
| Keyboard | the key events' virtual key codes (physical positions, as SDL's scancodes), modifiers left and right apart from the flags' device bits; Caps Lock is a press per toggle. All keys up when the window loses the focus. Press-and-hold's accent picker is off for the process |
| Mouse | **raw motion from GameController** (`GCMouse.mouseMovedHandler` on an input queue of its own, as it arrives): unaccelerated counts, the trackpad and a Magic Mouse included. The events' deltas (with the system's pointer acceleration, what SDL3 gave) are the fallback while no GCMouse reports, and with `VCS_MOUSE_RAW=0`. Capture: `CGAssociateMouseAndMouseCursorPosition(false)`, the cursor hidden and put in the window's middle. Buttons from `NSEvent.pressedMouseButtons` while over the window or captured; the wheel's notches as before (precise scrolling: a notch per 20 points). `VCS_MOUSE_RAW_SCALE=<f>` scales the raw counts; `VCS_MOUSE_LOG=1` prints both sources' distance every 10 s (their ratio is the sensitivity change) |
| Gamepads | `GCController` (the first with an extended profile), read through `capture` once a pump; `buttonA/B/X/Y` by position as before; family from the profile class (DualSense / DualShock, Xbox) or the product category (Nintendo). Rumble through CoreHaptics: a looping continuous pattern per handle (left = the large motor, right = the small one; one engine when the pad has no handles), its intensity a dynamic parameter |
| Sound | the default output unit (`kAudioUnitSubType_DefaultOutput`: follows the system's output device), 16-bit stereo at the runtime's rate converted by the unit, the device buffer set as SDL's hint did (1,024 frames; the log says what it got) |
| Time | `steady_clock`; `delayPrecise` = `mach_wait_until` to 1 ms before, then a spin (`PS2X_SLEEP_SPIN_US`); the timer alone woke late often enough to put 5% of frames a refresh later. The process holds a latency-critical activity (no App Nap or timer coalescing) |
| Dear ImGui | its macOS backend (`imgui_impl_osx.mm`, ARC); drawing stays the RHI's |

Checked (2026-12-09): the reference scenes (pause map 0.13, as before), the intro movies (all pictures shown, at most
0.07 s from the sound), a visible run quit through the control channel, `latency.py` against the SDL3 layer built
again for an A/B - 60 fps windowed 17.4-20.0 / 25.6-28.4 ms against SDL3's 17.6-18.4 / 26.2-26.7 (the same within this
Mac's spread), Display refresh full screen 21.5-22.2 / 22.4-30.7 (both a game frame short of the picture on screen,
PERFORMANCE.md 35). Not checked here: real keyboard / mouse / gamepad
input and rumble (test tools inject input above the platform layer, and no pad is attached), the mouse
sensitivity with raw counts, the gameplay checks (no card on this Mac).

## Debugging

- **Metal validation**: `MTL_DEBUG_LAYER=1` (add `MTL_DEBUG_LAYER_ERROR_MODE=nslog` to log instead of stopping).
  `PS2X_RHI_STATS=1` prints draws, passes, suspended passes and upload volume per frame every 5 s
  (`[rhi] metal per frame: ...`).
- **Crashes**: SIGSEGV / SIGBUS / SIGILL / SIGFPE print `[crash]` lines with each frame as `module+offset (symbol)` and
  an `atos -o <module> -l <load address> <addresses>` line that gives files and lines (`src/debug/crash.cpp`). Or
  `lldb -- build/vcs <iso>`.
- **Profiler**: `VCS_PROFILE=5` works as on Linux (`src/debug/profiler.cpp`): the sampler suspends each sampled thread
  through its Mach port, reads its PC and resumes it; `VCS_PROFILE_THREAD`, `VCS_PROFILE_SPIKES`,
  `VCS_PROFILE_GUEST_FILE` too. Mach-O's `dladdr` has no symbol sizes, so a generated function reaches up to the next
  one. `VCS_PROFILE_CALLERS` / `LINES`: Instruments' Time Profiler instead.
- **ThreadSanitizer**: a build of its own (`-fsanitize=thread` on every target, `PS2X_LTO=OFF`, in `build/tsan`); run it
  with `TSAN_OPTIONS=log_path=...`.

## The launcher

`VCSLauncher.app` (`python3 tools/build.py --launcher`, ~20 s): a SwiftUI app since 2026-12-09, built by the Command
Line Tools' `swiftc` and put together by `tools/launcher_app.py` (docs/LAUNCHER.md). Its Play page has macOS install
the Command Line Tools (`xcode-select --install`) before anything needs Python. `--self-test` is CI's and
`release.py`'s check.

## How the Mac does what the other platforms did

| Area | macOS | Why |
|---|---|---|
| Renderer | Metal | The platform's own API (no MoltenVK) |
| Shaders | MSL text (committed), compiled by the OS at run time | The Command Line Tools have no Metal compiler |
| SSE | sse2neon (precise) | The recompiled code keeps the EE's registers in SSE types |
| Rounding mode | FPCR | arm64 |
| Write watch | off | No gain measured on Linux; 16 KB pages here |
| Card creation time | `st_birthtimespec`, and the cards' `.ps2x-order` | The card's directory order |

## Work list

| Step | Status |
|---|---|
| Toolchain: Apple clang + ld64, ARM64 CPU level, CMake / Ninja downloads, `--check-deps` / `--install-deps` | done (2026-11-12) |
| The shader tools from pinned sources (FFmpeg too, until the movies got their own decoder on 2026-11-26) | done |
| Recompile on macOS; the game builds (`--quick`) | done: 10,386 generated files, unchanged; only our own code needed the SSE include |
| Runtime: FPCR, thread stacks, exe / data folders, card times, crash handler | done |
| Bit-exact checks: `PS2X_VU0_VERIFY=1`, `PS2X_HLE_VERIFY=1` (150 s, flyover + intro) | done: VU0 0 differences in millions of runs; HLE setup programs, re-draws, C++ clipper, env pass exact; world fast path 11 within 1 / 14 off of 2.56 M - as Windows' llvm-mingw reference |
| Metal RHI backend | runs: title, flyover and intro cutscene draw right, 60 fps at a 60 cap on an M1 (~1,500 draws, 28 passes, 1 suspended pass a frame); validation shows no errors |
| The launcher: Cocoa, Metal, Core Text | done: self-test, screenshots, the window |
| ThinLTO build (`--opt lto`) with ld64 | done: 3.5 min for the whole game on an M1 (8 cores, 16 GB); plays (intro cutscene: game 4.1 ms a frame) |
| Picture: Windows D3D11 reference vs macOS Metal (`scenes.py compare`) | Metal's capture made (`build/scenes/mac_metal`: loading, flyover, office cutscene, gameplay with the HUD, the pause map - all right by eye); the compare needs a reference capture from Windows |
| `--iop-tests` on macOS | done: 0 failures |
| The rig on macOS (2026-11-13, M1, window shown, from the user's Fort Baxter card - `build/rig/saves/fortbaxter`, a copy of their Mac save "1 Cleaning House") | controls_check 77 / 77 (after a fix to the check itself, below), hud_check, menu_check 33 / 33, prompts_check, trainer_check 41 / 41, saves.py (save, Load Game, delete, card backup), shakedown, haze_check: all pass. Quick tour (`--every 9 --limit 18`): 15 ok, 2 relocated, 1 falling at (-925, 1175) - the same as Windows (the known spot, PROGRESS.md). controls_check's "mouse pitch at once" assumed the camera at its lowest after its teleport; here it stayed up and the step ran into the game's upper limit (+0.252 for +0.3): the check now puts it at its lowest first. "A gun on a vehicle: the game's limit" read +67.5 deg once in three runs (5 frames after a large turn): timing, passed the other two. Not run yet: regress (needs Windows' baseline), soundcheck, soak, finale_check, cruise |
| The changes of 2026-11-13 / 14 on macOS (M1, quick build after `--recompile-if-needed`, window shown) | Full screen by default: a fresh copy with no vcs.ini starts full screen at the panel's own pixels (2880x1800), vertical sync on, 59 fps; shown test runs stay a window. MMI fix (issue 80): `VCS_SELFTEST=1` 0 failures - all seven macros through sse2neon, 0 of 64 inputs differ. Light trails: night downtown, the `[gs-hw] motion blur` ghost 33.3 ms behind at 30, 60 and 120 fps (3 / 4 / 7 pictures kept), the same frame rate with `PS2X_HW_BLUR_HISTORY=0`; at 3x scale + 4x MSAA (GPU-bound, ~23 fps) 22.3 against 23.6 fps without the history - the copy is still made each frame though nothing reads it below ~40 fps. Radio (issue 117): stations off the air count 30.0 a second at 60 and 120 fps (109 with `VCS_MUSIC_TIMESTEP=0`). hud_check and menu_check (33 / 33) pass |
| The changes of 2026-11-14 (sprint camera, particles / effects on the time step, the weaker blur, Reduce Post Processing Effects) on macOS (M1, quick build, window shown) | Builds without a warning or a recompile. `framerate_audit.py --only particles,effects --steps 30,60,144`: exhaust 267 / 273 / 271 ms, rain 1080 a second, PS2 frames, clouds, video flips, dash and lightning rolls the same at all three; explosions 3033 / 3017 / 3007 ms, 91 steps (a first 30 fps run read 3.28 s: the molotovs set off longer explosions near the spot in that run; a second gave 3033 ms). controls_check 78 / 78 twice (the sprint check -0.62 rad); a first run failed the two "in a car, free aim" checks once (drive-by camera mode 32, the camera not following) and stopped on the aim's lost target - not seen again in two runs. At 144 fps at night the blend is FIX 12 from the history; with Reduce Post Processing Effects on FIX 16 from the last frame, back to the history when off; the menu's Effects label shows whole. Found: shown test runs (`VCS_TEST_VISIBLE=1`, how this Mac runs them) rewrote the player's vcs.ini and ran at the player's timing - fixed (`VCS_KEEP_SETTINGS`, `toolchain.test_window`); vcs.ini unchanged byte for byte across controls_check since |
| The changes of 2026-11-26 / 27 (own MPEG-2 decoder, no FFmpeg, the recompiler's own libraries, own deflate, committed shaders) on macOS (M1, window shown) | Recompiler: `recompile.py --compare` against the Mac's previous generated/ee - identical, 10,386 files, the same 1196 warnings / 561 errors. Game: one break, `src/video/yuv.cpp` used `size_t` with only `<cstdint>` (Apple's libc++ does not bring it in) - `yuv.h` includes `<cstddef>`. A fresh build folder builds in 2 min 55 s (quick) fetching only SDL3, Dear ImGui and sse2neon, no glslang, no warning. `shaders.py check --rebuild`: the committed SPIR-V / MSL are the same bytes as a compile here. movie_check against Homebrew's FFmpeg (its yuv420p through the game's own BT.601 formula): STINGS 321 / 321, INTRO 2527 / 2527, none dropped, at most 0.07 s from the sound, lowest 57.38 dB (Windows: 57.5). From the Fort Baxter card: barracks and two city spots draw normally, screenshots through the control channel (our deflate) inflate through Python's zlib with valid CRCs. Launcher self-test (Metal, Core Text) and `release.py --platform macos --worktree`: 20 MB image, deps/ 63 MB (SDL3, Dear ImGui, sse2neon), all 41 MSL files inside, no game files |
| ARM memory ordering: a ThreadSanitizer run | done (200 s: boot, flyover, intro): one report - the pause menu reading a guest byte on the main thread (`vcs_frontend.cpp:92`) while the game thread writes it, an intended peek (one byte can't tear; at worst a frame late). Nothing on the render worker / GS stage handoffs. Gameplay not covered (no card) |
| Performance: `bench.py` | done (ThinLTO, M1, new game - no card): 60 fps at a 60 cap at every spot and on the drive; game thread 3.7-4.5 ms, render worker 2.3-3.6 ms, GS stage 2.1-3.9 ms a frame |
| `preserve_none` on arm64 | measured, left off: exceptions unwind through it on Darwin, but the game thread was 4.28 ms against 4.05 without (`ps2_guest_cc.h`) |
| NEON path for `vu1v` | not needed now: `vu1_programs=0` in play (the native draws replace them) |
| `cruise.py` (stutter), fewer pass suspends | to do (cruise needs a card) |
| Profiler (Mach thread sampling) | done |
| Release: `release.py --platform macos` (since 2026-12-09 `tools/release.sh`: Developer ID signed and notarized - docs/LAUNCHER.md; before, an ad-hoc signed `VCSLauncher.app` in a disk image, next to a link to Applications - `tools/dmg.py`), `update.py`, a CI job | done here (2026-11-14): the image (45 MB; the zip before it was 66) made, self-tested as a player starts it, mounted and checked (signature, link, layout) and opened in Finder: the two icons side by side, the volume with the launcher's icon. Found on the way: the self-test's `update.py install` wrote `__pycache__` into the bundle and broke its signature - the zip had shipped that way; the launcher now runs the bundle's scripts with `-B`. `update.py apply --zip X.dmg` replaces a bundle in place (not run against a real GitHub release yet); the CI job is written but hasn't run on GitHub |
| The tools on macOS' own Python (3.9.6, the Command Line Tools') | every tool parses; doctor.py runs |
