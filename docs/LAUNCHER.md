# Launcher and releases

`VCSLauncher.app` ("VCS Launcher"), the app in every release's disk image, takes a player from "dragged the app to
Applications" to "playing" without a terminal: it puts the release's files in place, finds and checks the disc, has
macOS install Apple's Command Line Tools, recompiles and builds the game with a progress bar, and starts it. It is a
front end over the Python tools in `tools/` - every button runs a script people can also run by hand - so the
launcher and the README's manual install are one pipeline.

Status (2026-12-09): a **SwiftUI** app for macOS 26 and newer, modelled on the user's MacAndreas launcher
(DECISIONS.md 2026-12-09 "The SwiftUI launcher"). Before, a C++ app with its own renderer, text and UI toolkit for
Windows, Linux and macOS (2026-11-01 - 2026-12-08, ~18,000 lines; its description is in this file's git history).

## Why

Distribution is source-only (DECISIONS.md 2026-10-21): the player's Mac compiles the game from their own disc, so the
launcher is also a build front end. The manual way (README) is the Command Line Tools, a clone, a terminal and
`python3 tools/build.py --recompile <disc>`; each step loses players.

## A release

**`tools/release.sh <version>`** makes a release, on the maintainer's Mac (the user's request, 2026-12-09): it checks
the tree (main, clean, the same as origin/main), that `VERSION` says the version and `docs/releases/v<version>.md` is
committed, that the tag is new here and on origin, the Developer ID certificate, the notary profile and `gh`; runs
`release.py --ref HEAD --identity auto --notary-profile frontline-notary`; asks; then tags (`git tag -a v<version>`),
pushes the tag and publishes the GitHub release (`gh release create`, the image and its `.sha256` - what `update.py`
looks for - titled "GTA Vice City Stories Launcher v<version>", the notes file as its text). `--dry-run` checks (reporting
what would stop a real release), builds an ad hoc signed image from the working tree and shows the commands;
`--yes` doesn't ask; `NOTARY_PROFILE` names another profile. CI (`.github/workflows/launcher.yml`) builds and
self-tests the launcher on pushes and makes an ad hoc image on a manual run; it publishes nothing.

`python3 tools/release.py` writes
`build/dist/VCS-Recomp-<version>-macos-arm64.dmg` (6 MB with the SwiftUI app; 45 MB with the C++ one and SDL3) and
its `.sha256`: a disk image that opens as one Finder window, `VCSLauncher.app` on the left and a link to Applications
on the right, to drag the one onto the other (DECISIONS.md 2026-11-14). `tools/dmg.py` makes it (the layout is the
image's `.DS_Store`, written by its own standard-library writer; the volume carries the app's icon; ULMO compression);
`python3 tools/dmg.py show X.dmg` prints the layout.

Inside the app, `Contents/Resources/release` holds the release's files:

| What | |
|---|---|
| the source | the repository at the tag (`git archive`; `--worktree` for tests) |
| `VERSION`, `RELEASE.json` | the release's number (the repository's `VERSION`; a `v*` tag must match it); its repository, commit and file list (tools/update.py) |
| `deps/` | the libraries the build would download (tools/deps.py): Dear ImGui and sse2neon - the build needs no internet |
| `THIRD_PARTY_LICENSES.txt` | their licences |

No Python is bundled: the Command Line Tools' `/usr/bin/python3` runs the tools. At first start (and after an update,
when `RELEASE.json` differs) the launcher copies the files into `~/Library/Application Support/VCSRecomp/install`
(`VCS_INSTALL_DIR` for tests) with `update.py install` and builds the game there. It runs the bundle's own copy of
`update.py` with `python3 -B -I`: a `__pycache__` written inside the bundle breaks its signature (it did, before
2026-11-14).

**No game code, ever**: `release.py` checks every file of the release before making the image - names (`*.iso`,
`SLUS_*`...), folders (`generated/`, `build/`, memory cards), content (a MIPS ELF header, an ISO 9660 volume at sector
16, anything over 200 MB) - and stops without writing it if one matches.

**The launcher and the scripts must match.** The app is built from the working tree; `--ref` (default HEAD) packages a
commit, and refuses a working tree with uncommitted changes (commit, `--worktree`, or `--allow-dirty`). Every release
runs its own app's `--self-test` with a fresh install folder (the files put in place, the scripts there, doctor's
answer) before making the image. The launcher itself checks at start that the scripts it runs are in `tools/`.

**Signed and notarized** (since 2026-12-09): with `--identity auto` release.py signs the app with the keychain's
Developer ID Application certificate, the hardened runtime and a secure timestamp (its executable, then the bundle,
which seals the release's files), and the image too; with `--notary-profile` it submits the image to Apple's notary
service (`notarytool submit --keychain-profile frontline-notary --wait`; on a rejection Apple's log goes to
`build/dist/notary-log.json`), staples the ticket and has Gatekeeper assess it. The release's files may hold no Mach-O
program (notarization refuses unsigned ones: release.py checks). Checked on 2026-12-09: a 0.4.0 test image accepted
(submission 84190ff4…), stapled, the image and the app inside it "Notarized Developer ID". Without `--identity` the
app is signed ad hoc as before (tests, CI); such a download needs System Settings > Privacy & Security > Open
Anyway. An app macOS runs from a quarantined download in place (App
Translocation) can't update itself: `update.py` refuses with "move it to Applications".

**File dates**: every file of a release has one date, a day before the commit (`release.zip_time`), so no file is ever
dated after the player's clock (a Ninja loop otherwise: `toolchain.fix_future_files` repairs a folder that has such
files anyway). `update.py` writes files with today's date, so an update still rebuilds what changed.

## The player's flow

One window (`Window`, 780 x 580 at least) with a sidebar, as MacAndreas: **Play**, **Saves**, **Settings**, **Logs**,
**Updates**; each page a grouped `Form`. macOS draws it all - light and dark, accent colour, keyboard focus, VoiceOver.

- **Play** (`PlayView.swift`), from top to bottom what the game needs:
  - a banner when a new release is out (Details, Update);
  - **Apple's Command Line Tools**, only while they are missing: *Install the Command Line Tools* runs
    `xcode-select --install` (macOS' own installer), *Check Again*. They are checked before Python is: without them
    `/usr/bin/python3` is a stub that opens that installer;
  - *Setting up* while the release's files go into place;
  - **Disc**: the image, *Choose…* (an open panel for `.iso`), a drop zone (the whole page takes an `.iso` from
    Finder). The disc is **never searched for** (the user's decision, 2026-12-09): only the image the player chooses
    or drops, remembered as `iso=` in the game's `vcs.ini` (doctor reads it back at the next start). The check is
    `tools/vcs_disc.py check --json` (SYSTEM.CNF's boot file, then the SHA-1 of `SLUS_215.90`, as the game does); a
    good disc goes into the build folder's `vcs.ini` as `iso=` (the game's own lines stay);
  - **Game**: what doctor says - built and current ("Built 2 days ago · optimised: ThinLTO… · version 0.3.0"), out of
    date with its reasons, or not built; doctor's folder / memory / CPU warnings; the **build type** (As before,
    Standard = ThinLTO, Quick = no LTO, Fastest = PGO: `build.py --opt`); *Build* / *Update the Build* / *Build Again*.
    A running build shows its stage, a bar (endless until the tool sends a count), the time so far and left, the
    stages done with their times, *Cancel* (asks first) and *Show Details* (the log's last 400 lines); a failure shows
    the code's title and what to do (`Errors.swift`, from the C++ launcher's table), the error's message, *Try Again*,
    *Open the Log*, *Make a Report*, and the log;
  - **Play** (the default button once the game is built): `vcs <disc>` from the build folder, its output in
    `run/launcher_game.log`; then "Playing · 12:34". By Settings the launcher hides until the game ends (the default),
    stays, or quits. A non-zero exit is explained from the game's exit codes (`src/disc/vcs_disc_id.h`: 2 no disc,
    3 unreadable, 4 wrong disc, 5 no window / graphics / sound) or the signal that ended it.
- **Saves**: the card's folder, *Back Up Now*, the backups (newest first, with their saves) and *Restore…* (asks first;
  the card is backed up before it is replaced) - `tools/backup.py`. The list includes the game's own `auto-*` backups.
- **Settings**: when the game starts; the **build folder** (`tools/build_dir.py`: *Choose Another Folder…* - an open
  panel, then `check` says whether it can be used and what it would mean, *Build Here* runs `set`; *Use the Default*
  runs `reset`); a daily update check; the folders in Finder.
- **Logs**: the build folder's logs and the game's, newest first, the selected one's last 256 KB (refreshed while it
  grows), *Make a Report* (`tools/report.py`: the zip shown in Finder), *Show in Finder*.
- **Updates**: this version and the source's; in a release, *Check Now* (`update.py check`), *Update Now*
  (`update.py apply`: the new image downloaded and mounted out of sight, its app copied with `ditto` where this one is -
  `VCS_APP_BUNDLE`), then **Restart**: the new app started with `--after-update <pid>` (it waits for this one to end,
  at most 15 s) and this one quits. A clone says to `git pull`.

The menu bar has *Check for Updates…*, and under Help *Show Logs*, *Make a Report* and the project's page. A finished
build posts a notification when the launcher isn't in front. The Mac is kept from idle sleep while a build, an install
or an update runs (`ProcessInfo.beginActivity`).

Cancel stops the whole tree: every tool runs in a process group of its own (`posix_spawn` with
`POSIX_SPAWN_SETPGROUP`), Cancel sends it SIGTERM (`killpg`) and SIGKILL 3 s later. Ninja gives each of its jobs a
group of its own and ends them when it is stopped. Checked on 2026-12-09: a Quick build cancelled at 12% with 20
compilers running - Python, CMake, Ninja and every compiler gone within a second. A new build continues where it
stopped.

## The launcher's own code

`launcher/` (Swift, ~1,700 lines; `launcher/AppIcon.png` the icon, 1024 px):

| File | What |
|---|---|
| `Sources/App.swift` | `@main`: the command-line forms (`Headless`), the `App` with its window and menus, `ContentView` (the sidebar) |
| `Sources/Model.swift` | `LauncherModel` (`@MainActor`): the state and every action - the doctor, the disc, runs of the tools (one at a time; background ones queue), the game, saves, the build folder, updates |
| `Sources/ToolTask.swift` | one run of a tool: its `@vcs` events into stages / progress / error; `Errors` (each code's title and fix, the game's exit codes) |
| `Sources/Spawn.swift` | processes: `posix_spawn` in their own group, no inherited descriptors (`POSIX_SPAWN_CLOEXEC_DEFAULT`), output read line by line on a thread |
| `Sources/Folders.swift` | where things are (the release's files, the install folder, the build folder as `toolchain.BUILD` finds it), the Command Line Tools and Python, `vcs.ini`'s `iso=`; `ViewState` |
| `Sources/PlayView.swift`, `OtherViews.swift` | the pages; `TaskView` (a run of a tool), `LogTail` |

**Built** by `tools/launcher_app.py` (`build.py --launcher`; ~20 s): `swiftc` from the Command Line Tools (Swift 5
mode, whole module, `-O`, `arm64-apple-macos26.0`), then the bundle put together in Python - `Info.plist`
(`plistlib`; bundle id `io.github.chocoguy.vcs-launcher`, the version from `VERSION`), `launcher.icns` (`sips` and
`iconutil` from `AppIcon.png`), an ad-hoc signature. No Xcode, no CMake. **No `@State`**: in the macOS 27 SDK it is a
macro whose compiler plugin only Xcode has (the Command Line Tools have Observation's, not SwiftUI's), so view-local
state is a small `ObservableObject` (`ViewState`) held by `@StateObject`. `@AppStorage`, `@StateObject`,
`@ObservedObject` and `@Published` are not macros.

The command line: `--check` (doctor's report), `--build [--iso X]`, `--play [--iso X]`, `--self-test [--iso X]`
(folder, the release's files in place, Python, the scripts, doctor's answer and next step, the disc check refusing a
missing and a text file, the icon), `--out FILE` (the output there: scripts, CI), `--after-update PID`. The
C++ launcher's `--screenshot` / `--hidden` test modes went with it: SwiftUI draws through AppKit, and the window is
checked by a person (or computer use, as on 2026-12-09).

## How it fits together

```
VCSLauncher.app (launcher/Sources: App, Model, ToolTask, Spawn, Folders, the views)
   ├─ itself: window, file panels, drops, vcs.ini's iso=, processes (process groups), the game, notifications
   └─ /usr/bin/python3 -I [-B] tools/<tool>.py ...  with VCS_PROGRESS=json
         doctor.py --json     the state: folder, memory, cpu, compiler, downloads, disc, build, "next"
         vcs_disc.py check ISO --json
         build.py --recompile-if-needed <iso> --progress json [--opt X]
         update.py install|check|apply, backup.py create|list|restore, report.py, build_dir.py check|set|reset
```

**Events** (tools/toolchain.py): with `--progress json` / `VCS_PROGRESS=json` the tools print, between their usual
lines, `@vcs {...}` lines: `{"stage": id, "title": text}`, `{"progress": n, "total": n, "eta": s, "note": text}` (at most
4 a second), `{"error": code, "message": text, "log": path}` (from `tc.fail(message, code, log)`;
`configure_failure` / `build_failure` read the code from the log; a tool that crashed: `exit_failure` and its log ends
with how it ended, `describe_exit`), `{"result": "ok", ...}`. Everything else is log.

**The game's link** (`toolchain._GameLink`, 2026-11-01): with ThinLTO the link is the longest step of a build, while
Ninja's count stands at its last step. A PRE_LINK command writes `game_link.started` in the build folder; build.py's
progress timer sees it and sends a `link` stage ("Linking and optimising the game (ThinLTO)") with the time so far
against the last link of the same kind (`link_times.json`), held at 99% until it ends, `"note": "linking"`.

**State files**: `generated/recompile_stamp.json` (`recompile.py --check`), `build/build_info.json` (source version,
generated inputs, optimisation, disc; written by a successful game build). The launcher's own settings are the app's
user defaults (build type, when the game starts, the daily update check).

## The tools (all usable without the launcher)

| Command | What |
|---|---|
| `python3 tools/doctor.py [--json] [--iso X]` | every check and the next step (disc, tools, build or play) |
| `python3 tools/vcs_disc.py check ISO [--json]` | the disc check |
| `python3 tools/build_dir.py [check PATH / set PATH / reset]` | where the game is built: a new or empty folder is used as it is, a build folder made before is used again, any other folder gets a `VCS-build` folder inside; refused inside the source folder (other than `build/`), on a file, where it can't be written. Kept in `.vcs-build-dir`; every tool follows it through `toolchain.BUILD`; `vcs.ini` comes along on `set`; the old folder is left as it was |
| `python3 tools/build.py --recompile-if-needed [ISO] [--progress json]` | recompile only when stale, then build |
| `python3 tools/build.py --launcher` | the launcher (`VCSLauncher.app` in the root; `tools/launcher_app.py`) |
| `python3 tools/build.py --install-deps` | `xcode-select --install` |
| `python3 tools/backup.py create / list / restore NAME [--force]` | the card zipped with a manifest of every entry's times; restore backs up the current card first and puts the times back; refused while the game runs |
| `python3 tools/report.py [OUT]` | build logs, the newest game logs (crash reports included), state files, doctor's JSON, the Mac's model and macOS version; never the disc, generated code or the card |
| `python3 tools/update.py check / apply [--zip F] / install --from A --to B` | GitHub's newest release vs `RELEASE.json`; apply puts the new app where this one is (`VCS_APP_BUNDLE`) and says `restart: true`; install copies a release's files into the install folder (changed files only, the ones dropped removed, `build/` and `generated/` kept) |
| `python3 tools/deps.py list / fetch [DIR] / check [DIR]` | the FetchContent pins (one list) |
| `python3 tools/release.py [--ref vX / --worktree] [--launcher APP]` | the release's disk image |

## Checked (2026-12-09, the SwiftUI launcher)

- Built with the Command Line Tools only (`DEVELOPER_DIR=/Library/Developer/CommandLineTools`, Swift 6.4, the macOS
  27.2 SDK): no error, no warning.
- `--self-test` from the clone: all checks ok. `release.py --worktree`: the app put 862 files into a fresh install
  folder with the bundle's `update.py`, passed its self-test there (doctor's next step: disc), the image 6 MB.
- The window, by computer use: every page; Play with the disc found by doctor (from `vcs.ini`) and checked; *Update
  the Build* ran the recompile from the disc (its output byte for byte the same, so nothing to compile) and the build
  with its stages and times; a Quick build cancelled at 12% (above).
- Not checked: a first start from the disk image on a Mac without the Command Line Tools; *Update Now* against a real
  GitHub release (none of this fork's yet); a notification's permission prompt.

## Not done / next

- The first `v*` tag of the fork publishes its first release (CI is set up for it).
