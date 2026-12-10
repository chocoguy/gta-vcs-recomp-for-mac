# GTA: Vice City Stories — Native Apple Silicon Port

![alt text](https://mangogravy.com/VCS-Mac-Logo.jpg)

This is a specialized build of gothamor's vcs-recomp project.
The intent is to create a specialized build for macOS, stripping out the unnecessary multi-platform bloat so the game runs smoothly.

Changes

- Improved Camera Controls
- Eliminated observable input lag
- Native platform layer added for input
- Native Metal features added

## Installation

You need an Apple Silicon Mac (M1 or newer) on macOS 26 or later, about 3 GB of free space, and your own copy of
GTA: Vice City Stories for the PS2 (USA, SLUS-21590) as an `.iso`. No game files come with this project.

1. Download the latest `VCS-Recomp-<version>-macos-arm64.dmg` from the
   [Releases](https://github.com/chocoguy/gta-vcs-recomp-for-mac/releases) page.
2. Open it and drag **VCSLauncher** to **Applications**, then start it from there.
3. On the **Play** page:
   - If asked, choose **Install the Command Line Tools** (Apple's free compiler) and then **Check Again** when
     macOS's installer has finished.
   - Choose (or drop) your `.iso` under **Disc**.
   - Choose **Build**. The first build compiles the game from your disc and takes about 10–20 minutes.
   - Choose **Play**.

Saves and settings live in `~/Library/Application Support/VCSRecomp`. The game's own settings are in-game (F2).
Updates: the launcher's **Updates** page.

## Development

You need Apple's Command Line Tools (`xcode-select --install`). Xcode isn't required. CMake and Ninja are used from
your `PATH` (Homebrew's work) or downloaded by the build.

```bash
python3 tools/build.py --recompile "path/to/your.iso"   # disc -> generated C++ -> build/vcs (first time, slow)
python3 tools/build.py                                   # rebuild after code changes
python3 tools/build.py --quick                           # no LTO: much faster relinks while iterating
python3 tools/run.py 0 play                              # play (window; log in build/run/play.log)
python3 tools/build.py --launcher                        # the SwiftUI launcher -> VCSLauncher.app in the repo root
python3 tools/shaders.py check                           # compile the Metal shaders on this Mac
```

- Never commit game code or data: no `.iso`, no ELF, nothing from `generated/`.
- Read [AGENTS.md](AGENTS.md) first. It has the rules, the layout and every tool. The details are in `docs/`
  ([MACOS.md](docs/MACOS.md), [LAUNCHER.md](docs/LAUNCHER.md), [PERFORMANCE.md](docs/PERFORMANCE.md),
  [DECISIONS.md](docs/DECISIONS.md)).
- Test runs are hidden and use card copies in `build/rig/saves/`, never your own card. The checks are
  `tools/controls_check.py`, `tools/scenes.py`, `tools/latency.py` and the others listed in AGENTS.md.
- Releases: bump `VERSION`, commit `docs/releases/v<version>.md`, then run `tools/release.sh <version>`. It signs
  with the Developer ID, notarizes, tags and publishes. Use `--dry-run` to try it first.

## License

GPL-3.0 (inherited from PS2Recomp). Grand Theft Auto and all game content are property of Rockstar Games /
Take-Two Interactive.
