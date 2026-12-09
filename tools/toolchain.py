"""Shared helpers for the build scripts (tools/build.py, recompile.py, run.py, ...). Standard library only.

macOS on Apple Silicon only (DECISIONS.md 2026-12-08): Apple's clang, linker (ld64), git and python3 from the Command
Line Tools (or Xcode, never needed); CMake and Ninja from PATH / Homebrew / CMake.app, else downloaded into
build/build-tools.
"""
import glob
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import threading
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# The build folder: build/ in the repository, or one chosen elsewhere (another drive...) - VCS_BUILD_DIR for one run,
# or kept in .vcs-build-dir (tools/build_dir.py, the launcher's Folder step). The built game, its vcs.ini, the CMake
# trees and the logs live there; the source and generated/ stay here. The test tools keep their output in build/.
DEFAULT_BUILD = os.path.join(ROOT, "build")
BUILD_POINTER = os.path.join(ROOT, ".vcs-build-dir")


def read_build_pointer():
    try:
        with open(BUILD_POINTER, encoding="utf-8") as f:
            value = f.read().strip()
        return os.path.abspath(value) if value else None
    except OSError:
        return None


BUILD = os.path.abspath(os.environ.get("VCS_BUILD_DIR") or read_build_pointer() or DEFAULT_BUILD)
BUILD_DIR = os.path.join(BUILD, "release")


def show(path):
    """A path for messages: relative to the repository when it is inside it, else absolute (the build folder can be on
    another drive, where os.path.relpath fails)."""
    path = os.path.abspath(path)
    try:
        rel = os.path.relpath(path, ROOT)
    except ValueError:
        return path
    return path if rel.startswith("..") else rel
# Apple Silicon only (DECISIONS.md 2026-12-08); kept for the tools that still ask
IS_MACOS = platform.system() == "Darwin"

# our progress lines and the tools' output interleave in order even when stdout is a pipe. UTF-8 whatever the locale:
# the launcher reads UTF-8, and PYTHONIOENCODING / PYTHONUTF8 do nothing under -I (isolated mode ignores PYTHON*
# variables). errors="replace": printing a name never stops a tool (issue 62).
for _stream in (sys.stdout, sys.stderr):
    if hasattr(_stream, "reconfigure"):
        _stream.reconfigure(encoding="utf-8", errors="replace", line_buffering=_stream is sys.stdout or None)
ISO_GLOB = "*Vice City Stories*.iso"


def exe(path):
    """`path` as an executable's name (no suffix on macOS; kept for the tools that build names with it)."""
    return path


GHIDRA_VERSION = "12.1.4"  # the analysed EE project and the ghidra-emotionengine-reloaded extension are for this one


def ghidra_home(env_var="GHIDRA_HOME"):
    """The Ghidra install the analysis tools use: `env_var`, else scoop's GHIDRA_VERSION, else scoop's current. Scoop
    moves `current` to newer releases (12.2 wants JDK 25, so the headless tools stopped starting, 2026-10-31)."""
    if os.environ.get(env_var):
        return os.environ[env_var]
    apps = os.path.join(os.path.expanduser("~"), "scoop", "apps", "ghidra")
    pinned = sorted(d for d in (os.listdir(apps) if os.path.isdir(apps) else []) if d.startswith(GHIDRA_VERSION))
    return os.path.join(apps, pinned[-1] if pinned else "current")


def game_exe(build_dir):
    """vcs.exe of a build tree: the main one (build/release) puts it at the top of build/ (CMakeLists.txt), others
    (build/pgo-gen) in their own runtime folder."""
    if os.path.normcase(os.path.abspath(build_dir)) == os.path.normcase(os.path.abspath(BUILD_DIR)):
        return exe(os.path.join(BUILD, "vcs"))
    return exe(os.path.join(build_dir, "third_party", "PS2Recomp", "ps2xRuntime", "vcs"))


# where vcs.exe was built before it moved to build/ (2026-10-29): build.py takes the player's vcs.ini from there
OLD_GAME_DIR = os.path.join(BUILD_DIR, "third_party", "PS2Recomp", "ps2xRuntime")


# VCS_EXE=<path>: run another build (tools/run.py and everything on top of it), e.g. the instrumented PGO build
VCS_EXE = os.environ.get("VCS_EXE") or game_exe(BUILD_DIR)
RECOMP_EXE = exe(os.path.join(BUILD_DIR, "third_party", "PS2Recomp", "ps2xRecomp", "ps2_recomp"))
PY = [sys.executable, "-I"]


def tool(name):
    return os.path.join(ROOT, "tools", name)


# ---- events for the launcher ------------------------------------------------------------------------------------
# With --progress json (build.py) or VCS_PROGRESS=json the tools also print machine-readable lines, `@vcs {...}`, between
# their usual output: the launcher (launcher/, docs/LAUNCHER.md) reads those and shows the rest as the log. One JSON
# object per line: {"stage": id, "title": text}, {"progress": done, "total": n, "eta": s, "note": text},
# {"error": code, "message": text, "log": path}, {"result": "ok", ...}. Child tools inherit the mode (environment).
EVENT_PREFIX = "@vcs "


def json_progress():
    return os.environ.get("VCS_PROGRESS") == "json"


def set_json_progress():
    os.environ["VCS_PROGRESS"] = "json"


def event(**fields):
    if json_progress():
        print(EVENT_PREFIX + json.dumps(fields), flush=True)


def stage(stage_id, title):
    """A new step of a long run, for the launcher (the tools print their own `[tag] ...` line for people)."""
    event(stage=stage_id, title=title)


def fail(message, code="error", log=None):
    """Stops with `error: message`. `code` names the failure for the launcher (its table of messages and fixes)."""
    event(error=code, message=message, log=show(log).replace(os.sep, "/") if log else None)
    sys.exit("error: " + message)


def ini_value(path, key):
    """`key=value` from an ini-style file (vcs.ini), None when absent."""
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                k, sep, value = line.partition("=")
                if sep and k.strip().lower() == key and value.strip():
                    return value.strip().strip('"')
    except OSError:
        pass
    return None


# vcs.ini next to vcs.exe (the player's settings and iso=), and the repository root's (older setups)
GAME_INI = os.path.join(BUILD, "vcs.ini")
ROOT_INI = os.path.join(ROOT, "vcs.ini")


def find_iso(given=None):
    """The disc image: `given`, VCS_ISO, iso=... in build/vcs.ini (the one vcs.exe reads) or the repository root's
    vcs.ini, or a '*Vice City Stories*.iso' in the repository root."""
    if given:
        if not os.path.isfile(given):
            fail("disc image not found: " + given, "disc_not_found")
        return os.path.abspath(given)
    if os.environ.get("VCS_ISO"):
        return find_iso(os.environ["VCS_ISO"])
    for ini in (GAME_INI, ROOT_INI):
        value = ini_value(ini, "iso")
        if value:
            return find_iso(value)
    found = sorted(glob.glob(os.path.join(ROOT, ISO_GLOB)))
    if found:
        return found[0]
    fail("no disc image: pass your Vice City Stories (USA) .iso, set VCS_ISO, or put the .iso in the repository root",
         "no_disc")


# ---- the source's identity --------------------------------------------------------------------------------------
def source_version():
    """VERSION (a release's number) and the git commit when this is a clone: {"version": "0.1.0", "commit": "abc..."}
    ("" for what isn't there). Read from the files, so it works without git installed."""
    version = ""
    try:
        with open(os.path.join(ROOT, "VERSION"), encoding="utf-8") as f:
            version = f.read().strip()
    except OSError:
        pass
    return {"version": version, "commit": git_commit()}


def git_commit():
    git = os.path.join(ROOT, ".git")
    if os.path.isfile(git):  # a worktree: "gitdir: <path>"
        with open(git, encoding="utf-8") as f:
            git = f.read().partition(":")[2].strip()
    try:
        with open(os.path.join(git, "HEAD"), encoding="utf-8") as f:
            head = f.read().strip()
    except OSError:
        return ""
    if not head.startswith("ref:"):
        return head
    ref = head[4:].strip()
    common = git
    try:  # a worktree keeps its refs in the main repository (commondir)
        with open(os.path.join(git, "commondir"), encoding="utf-8") as f:
            common = os.path.normpath(os.path.join(git, f.read().strip()))
    except OSError:
        pass
    for base in (git, common):
        try:
            with open(os.path.join(base, ref), encoding="utf-8") as f:
                return f.read().strip()
        except OSError:
            pass
        try:
            with open(os.path.join(base, "packed-refs"), encoding="utf-8") as f:
                for line in f:
                    parts = line.split()
                    if len(parts) == 2 and parts[1] == ref:
                        return parts[0]
        except OSError:
            pass
    return ""


def test_window(env, visible=False):
    """Test runs are hidden by default (the user's choice, 2026-10-24): no window on the desktop, physical input
    ignored, driven through the control channel (tools/gamectl.py). Sound stays on (PS2X_AUDIO=1; the user mutes the
    game in Windows). visible=True: a run started by hand (run.py without --hidden), the player's own game in a
    window. VCS_TEST_VISIBLE=1 only shows a test run's window (the Mac's test runs, the user's choice): the run is
    still a test - the player's vcs.ini is never rewritten (VCS_KEEP_SETTINGS) and the timing is pinned as below.
    Before 2026-11-14 a shown test run was treated as a run by hand: controls_check's volume levels, bindings and
    "Reset all settings" landed in the player's vcs.ini, and the checks ran at the player's frame rate."""
    if visible:
        env.pop("PS2X_HIDDEN", None)
        # players start in full screen (2026-11-13); a shown test run stays a window at its own size
        env.setdefault("VCS_FULLSCREEN", "0")
        return env
    if os.environ.get("VCS_TEST_VISIBLE") == "1":
        env.pop("PS2X_HIDDEN", None)
        env.setdefault("VCS_FULLSCREEN", "0")
        env["VCS_KEEP_SETTINGS"] = "1"  # settings changed by the test last for this run only, as in a hidden run
    else:
        env["PS2X_HIDDEN"] = "1"
    env.setdefault("PS2X_AUDIO", "1")
    # the timing the regression baselines and checks were made with: original, 30 fps. Players' default is 60 with
    # frame-rate independent timing (2026-10-30); a test that wants another sets VCS_TIMING / VCS_FPS itself, and one
    # that tests the setting (controls_check: the presets) passes VCS_TIMING="" - set, so not pinned, and empty, so
    # the game ignores it and the setting stays unlocked
    env.setdefault("VCS_TIMING", "0")
    env.setdefault("VCS_FPS", "30")
    return env


def tail(path, lines=20):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return "".join(f.readlines()[-lines:])
    except OSError:
        return ""


def read_png(path):
    """An 8-bit RGB / RGBA PNG (the game's screenshots) without Pillow: (width, height, rows of RGB bytes)."""
    import struct
    import zlib
    data = open(path, "rb").read()
    pos, idat, width, height, colour = 8, b"", 0, 0, 2
    while pos < len(data):
        length, = struct.unpack(">I", data[pos:pos + 4])
        kind, chunk = data[pos + 4:pos + 8], data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if kind == b"IHDR":
            width, height, _, colour = struct.unpack(">IIBB", chunk[:10])
        elif kind == b"IDAT":
            idat += chunk
    raw = zlib.decompress(idat)
    bpp = 4 if colour == 6 else 3
    stride = width * bpp
    rows, prev, i = [], bytearray(stride), 0
    for _ in range(height):
        kind, line = raw[i], bytearray(raw[i + 1:i + 1 + stride])
        i += 1 + stride
        for x in range(stride):  # the PNG filters
            a = line[x - bpp] if x >= bpp else 0
            b, c = prev[x], (prev[x - bpp] if x >= bpp else 0)
            if kind == 1:
                line[x] = (line[x] + a) & 255
            elif kind == 2:
                line[x] = (line[x] + b) & 255
            elif kind == 3:
                line[x] = (line[x] + (a + b) // 2) & 255
            elif kind == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[x] = (line[x] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        rows.append(bytes(line) if bpp == 3 else bytes(v for k, v in enumerate(line) if k % 4 != 3))
        prev = line
    return width, height, rows


# ---- progress ---------------------------------------------------------------------------------------------------
def _duration(seconds):
    seconds = int(seconds)
    return "%dh%02dm" % (seconds // 3600, seconds // 60 % 60) if seconds >= 3600 else "%dm%02ds" % (seconds // 60, seconds % 60)


class Progress:
    """One status line for a long step: `[build] 1234/10512 11%  3m12s, ~24m left  compiling`.

    On a terminal the line is redrawn in place every second (a timer keeps it moving while the tool is quiet, e.g.
    a ThinLTO link); when stdout is a pipe or a file it prints a line at every 5% and at least once a minute.
    Steps without a count (CMake configure, the recompiler) show the elapsed time only. Use as a context manager.
    """

    def __init__(self, label):
        self.label = label
        self.done = self.total = 0
        self.note = ""
        self.start = time.time()
        self.tty = sys.stdout.isatty()
        self.lock = threading.Lock()
        self.shown = ""  # what the in-place line holds (a terminal)
        self.last_print = self.start
        self.last_pct = -5
        self.stop = threading.Event()
        self.timer = threading.Thread(target=self._tick, daemon=True)
        self.poll = None  # called every second from the timer (cmake_build: has the game's link started?)
        self.step_eta = True  # False: the note says what is left (a link); Ninja's count says nothing about it
        self.events = True  # False: someone else sends the launcher's progress events (the link's own)

    def __enter__(self):
        self.timer.start()
        return self

    def __exit__(self, kind, value, trace):
        self.stop.set()
        self.timer.join()
        with self.lock:
            self._clear()

    def _text(self):
        elapsed = time.time() - self.start
        if self.total:
            text = "%s %d/%d %d%%  %s" % (self.label, self.done, self.total, 100 * self.done // self.total, _duration(elapsed))
            if 0 < self.done < self.total and elapsed > 10 and self.step_eta:
                text += ", ~%s left" % _duration(elapsed * (self.total - self.done) / self.done)
        else:
            text = "%s %s" % (self.label, _duration(elapsed))
        return text + ("  " + self.note if self.note else "")

    def _clear(self):
        if self.tty and self.shown:
            sys.stdout.write("\r" + " " * len(self.shown) + "\r")
            sys.stdout.flush()
            self.shown = ""

    def _draw(self, force=False):
        now = time.time()
        if self.tty:
            text = self._text()
            width = shutil.get_terminal_size((120, 20)).columns - 1
            text = text[:width]
            sys.stdout.write("\r" + text + " " * max(0, len(self.shown) - len(text)))
            sys.stdout.flush()
            self.shown = text
            return
        pct = 100 * self.done // self.total if self.total else -1
        if force or pct >= self.last_pct + 5 or now - self.last_print >= 60:
            print(self._text())
            self.last_print = now
            if pct >= 0:
                self.last_pct = pct - pct % 5

    def _tick(self):
        while not self.stop.wait(1.0):
            if self.poll:
                self.poll()
            with self.lock:
                self._draw()

    def update(self, done=None, total=None, note=None):
        with self.lock:
            if done is not None:
                self.done = done
            if total is not None:
                self.total = total
            if note is not None:
                self.note = note
            self._draw()
            self._event()

    def _event(self):
        """A progress event for the launcher, at most 4 a second (Ninja steps come by the hundred)."""
        now = time.time()
        if not json_progress() or not self.events or (now - getattr(self, "_last_event", 0) < 0.25 and self.done < self.total):
            return
        self._last_event = now
        elapsed = now - self.start
        eta = int(elapsed * (self.total - self.done) / self.done) if 0 < self.done < self.total and elapsed > 10 else None
        event(progress=self.done, total=self.total, eta=eta, note=self.note)

    def message(self, text):
        """A line printed above the status line (errors, link steps)."""
        with self.lock:
            self._clear()
            print(text, end="" if text.endswith("\n") else "\n")
            self._draw()

    def summary(self):
        return "%s %s" % (self.label, _duration(time.time() - self.start)) + (" (%d steps)" % self.total if self.total else "")


def run_with_progress(cmd, log, label, cwd=ROOT, env=None):
    """Runs `cmd` with its output to `log` under an elapsed-time line; returns the exit code. A failure ends the log
    with how the program ended (describe_exit): a crash leaves nothing else there."""
    cmd = resolve(cmd, env)
    os.makedirs(os.path.dirname(os.path.abspath(log)), exist_ok=True)  # a fresh checkout has no build/ yet
    with open(log, "w", encoding="utf-8") as f, Progress(label) as progress:
        try:
            code = subprocess.run(cmd, cwd=cwd, env=env, stdout=f, stderr=subprocess.STDOUT).returncode
        except OSError as e:
            fail("could not start %s: %s" % (cmd[0], e), "no_cmake" if _is_cmake(cmd) else "error")
        if code != 0:
            f.write("\n[%s] %s ended after %s: %s\n" % (os.path.basename(sys.argv[0]) or "tools",
                                                       os.path.basename(cmd[0]), _duration(time.time() - progress.start),
                                                       describe_exit(code)))
    print(progress.summary())
    return code


# ---- the CPU ----------------------------------------------------------------------------------------------------
# Apple Silicon only (PS2X_CPU=ARM64, ReleaseMode.cmake: the M1's baseline, which every M-series chip runs). An Intel
# Mac can't build or run this port.
CPU_LEVELS = ("ARM64",)
CPU_TEXT = {"ARM64": "Apple Silicon (arm64)"}


def cpu_level():
    """"ARM64" on Apple Silicon, None on anything else (not supported)."""
    return "ARM64" if IS_MACOS and platform.machine().lower() in ("arm64", "aarch64") else None


def cpu_name():
    """The CPU's name for messages ("" when unknown)."""
    try:
        return subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True,
                              timeout=10).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def check_cpu():
    """The CPU level, or stop: only Apple Silicon runs the game (code cpu_unsupported)."""
    level = cpu_level()
    if level is None:
        fail("this machine's processor (%s) isn't Apple Silicon: this port is for Apple Silicon Macs only (M1 or newer)"
             % (cpu_name() or platform.machine() or "unknown"), "cpu_unsupported")
    return level


def cached_value(build_dir, key):
    """A value from build_dir's CMakeCache.txt (None when absent)."""
    try:
        with open(os.path.join(build_dir, "CMakeCache.txt"), encoding="utf-8", errors="replace") as f:
            for line in f:
                k, sep, value = line.partition("=")
                if sep and k.split(":")[0] == key:
                    return value.strip()
    except OSError:
        pass
    return None


# ---- how a program ended ----------------------------------------------------------------------------------------
def describe_exit(code):
    """A line saying how a program ended: "exit code 1", or "killed by SIGILL (an instruction ...)"."""
    if code is None:
        return "no exit code"
    if code < 0:  # POSIX: killed by a signal
        import signal
        try:
            name = signal.Signals(-code).name
        except ValueError:
            name = "signal %d" % -code
        hint = {"SIGILL": "an instruction this CPU doesn't have: built for a newer CPU?", "SIGSEGV": "the program crashed",
                "SIGKILL": "killed (out of memory?)", "SIGABRT": "the program stopped itself"}.get(name, "")
        return "killed by %s%s" % (name, " (%s)" % hint if hint else "")
    return "exit code %d" % code


def exit_failure(code):
    """The launcher's name for a program's crash, or None for an ordinary failure."""
    if code == -4:  # SIGILL
        return "illegal_instruction"
    return None


# ---- compiler environment ---------------------------------------------------------------------------------------
MIN_CLANG = 19  # PS2_GUEST_CC's preserve_none (ps2_guest_cc.h)


def clang_version(clang):
    """The major version of a clang binary, 0 when it doesn't run."""
    try:
        out = subprocess.run([clang, "--version"], capture_output=True, text=True, timeout=30).stdout
    except (OSError, subprocess.SubprocessError):
        return 0
    m = re.search(r"clang version (\d+)", out)
    return int(m.group(1)) if m else 0


def build_env():
    """Environment for CMake / Ninja / the compiler: this one - Apple's clang is found through xcrun
    (compiler_defines); Homebrew's LLVM is never taken (its bitcode can't go through ld64's ThinLTO)."""
    return dict(os.environ)


def _which(name, env):
    return shutil.which(name, path=env.get("PATH"))


def resolve(cmd, env):
    """`cmd` with a bare program name replaced by its full path: cmake is build_tools' choice, anything else is looked
    up on `env`'s PATH."""
    if env is None or os.path.dirname(cmd[0]):
        return cmd
    if cmd[0] == "cmake":
        return [build_tools(env)["cmake"]] + list(cmd[1:])
    found = _which(cmd[0], env)
    return [found] + list(cmd[1:]) if found else cmd


def _is_cmake(cmd):
    return os.path.splitext(os.path.basename(cmd[0]))[0].lower() == "cmake"


# ---- CMake and Ninja --------------------------------------------------------------------------------------------
# Players have CMake from anywhere - Homebrew, CMake.app, pip, CLion - or not at all. build_tools() takes the first CMake >= MIN_CMAKE and Ninja >= MIN_NINJA that
# run, from env's PATH first and then from the places those leave them, and downloads the projects' own builds (pinned,
# SHA-256 checked) into build/build-tools when none will do. The build runs them by full path (resolve,
# compiler_defines' CMAKE_MAKE_PROGRAM), never by name. VCS_CMAKE / VCS_NINJA choose them by hand.
MIN_CMAKE = (3, 21)  # cmake_minimum_required in CMakeLists.txt and launcher/
MIN_NINJA = (1, 10)
TOOLS_DIR = os.path.join(BUILD, "build-tools")
# (url, sha256, the folder it is unpacked to). The versions the dev machine builds with (2026-10-31); the CMake hash is
# Kitware's (cmake-4.4.5-SHA-256.txt), Ninja publishes none: hashed when pinned.
CMAKE_DOWNLOADS = {
    # the program is in CMake.app/Contents/bin (TOOL_BIN_DIRS)
    "macos": ("https://github.com/Kitware/CMake/releases/download/v4.4.5/cmake-4.4.5-macos-universal.tar.gz",
              "679e77a96b9ef9484cc6c1445255fc4f84206b48a65420efbedf16bdab55fbff", "cmake-4.4.5-macos-universal"),
}
NINJA_DOWNLOADS = {
    "macos": ("https://github.com/ninja-build/ninja/releases/download/v1.13.2/ninja-mac.zip",
              "c99048673aa765960a99cf10c6ddb9f1fad506099ff0a0e137ad8960a88f321b", "ninja-1.13.2"),
}
# where a downloaded tool's program is, inside its folder (macOS' CMake is an app bundle)
TOOL_BIN_DIRS = ("bin", os.path.join("CMake.app", "Contents", "bin"), "")
_PROBED = {}  # (tool, path) -> version tuple or None: each candidate runs once per process


def download_platform():
    """The key of CMAKE_DOWNLOADS / NINJA_DOWNLOADS: the universal macOS builds."""
    return "macos"


def _probe(tool, path, run):
    key = (tool, os.path.normcase(os.path.abspath(path)))
    if key not in _PROBED:
        _PROBED[key] = None
        try:
            _PROBED[key] = run(path)
        except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError):
            pass
    return _PROBED[key]


def cmake_version(path):
    """(major, minor, patch) of a CMake that runs and makes Ninja builds, else None."""
    def run(path):
        caps = json.loads(subprocess.run([path, "-E", "capabilities"], capture_output=True, text=True,
                                         timeout=60).stdout)
        if not any(g.get("name") == "Ninja" for g in caps.get("generators", [])):
            return None
        v = caps["version"]
        return int(v["major"]), int(v["minor"]), int(v["patch"])
    return _probe("cmake", path, run)


def ninja_version(path):
    """(major, minor, patch) of a Ninja that runs, else None."""
    def run(path):
        out = subprocess.run([path, "--version"], capture_output=True, text=True, timeout=60).stdout
        m = re.match(r"(\d+)\.(\d+)(?:\.(\d+))?", out.strip())
        return (int(m.group(1)), int(m.group(2)), int(m.group(3) or 0)) if m else None
    return _probe("ninja", path, run)


def _numbers(path):
    return [int(n) for n in re.findall(r"\d+", path)]


def _newest(pattern):
    """The folders matching `pattern`, the highest version number first."""
    return sorted(glob.glob(pattern), key=_numbers, reverse=True)


def _tool_dirs(env):
    """Where CMake and Ninja may be, in order: env's PATH (what the player chose comes first), then the places
    installers leave them without (always) adding them to PATH, pip's, and last build_tools' own downloads."""
    home = os.path.expanduser("~")
    dirs = [p.strip().strip('"') for p in env.get("PATH", "").split(os.pathsep)]
    dirs += ["/opt/homebrew/bin", "/usr/local/bin", "/Applications/CMake.app/Contents/bin",
             os.path.join(home, "Applications", "CMake.app", "Contents", "bin")]
    import sysconfig
    for scheme in (None, os.name + "_user"):  # pip's cmake / ninja packages for this Python
        try:
            dirs.append(sysconfig.get_path("scripts", scheme) if scheme else sysconfig.get_path("scripts"))
        except KeyError:
            pass
    key = download_platform()
    for downloads in (CMAKE_DOWNLOADS, NINJA_DOWNLOADS):
        if key in downloads:
            dirs += [os.path.join(TOOLS_DIR, downloads[key][2], sub) for sub in TOOL_BIN_DIRS]
    unique, seen = [], set()
    for d in dirs:
        norm = os.path.normcase(os.path.abspath(d)) if d else ""
        if norm and norm not in seen and os.path.isdir(d):
            seen.add(norm)
            unique.append(d)
    return unique


def _find_tool(names, probe, minimum, dirs):
    """(path, version, [(path, version) skipped]) of the first program called one of `names` in `dirs` that runs and
    is at least `minimum`."""
    skipped = []
    for d in dirs:
        for name in names:
            path = shutil.which(name, path=d)
            if not path:
                continue
            version = probe(path)
            if version and version >= minimum:
                return path, version, skipped
            skipped.append((path, version))
    return None, None, skipped


def _version_text(version):
    return ".".join(str(n) for n in version)


CMAKE_HINT = "install it (https://cmake.org/download, or your system's cmake / ninja package)"


def _download_tool(title, downloads, probe, minimum, names, hint=CMAKE_HINT, code="no_cmake", need=None):
    """Unpacks this platform's build from `downloads` into TOOLS_DIR (once) and returns its program; fails (`code`,
    with `hint` on what to do instead) when there is none for this machine or it can't be fetched."""
    import hashlib
    import http.client
    import tarfile
    import urllib.request
    import zipfile
    key = download_platform()
    need = need or "%s %s or newer" % (title, _version_text(minimum))
    if key not in downloads:
        fail("%s not found and there is no build of it to download for this machine: %s" % (need, hint), code)
    url, sha256, folder = downloads[key]
    target = os.path.join(TOOLS_DIR, folder)
    archive = os.path.join(TOOLS_DIR, url.rsplit("/", 1)[1])
    unpacked = target + ".unpack"
    stage("download_" + title.lower(), "Downloading " + title)
    print("[toolchain] no %s found: downloading %s" % (need, url))
    try:
        os.makedirs(TOOLS_DIR, exist_ok=True)
        digest = hashlib.sha256()
        with urllib.request.urlopen(url, timeout=120) as r, open(archive + ".part", "wb") as f, \
                Progress("[toolchain] " + title) as progress:
            total = int(r.headers.get("Content-Length") or 0)
            done = 0
            while True:
                block = r.read(1 << 20)
                if not block:
                    break
                f.write(block)
                digest.update(block)
                done += len(block)
                progress.update(done >> 20, total >> 20, "MB")
    except (OSError, http.client.HTTPException) as e:
        fail("%s not found, and downloading it failed (%s). Check the internet connection, or %s" % (need, e, hint),
             "download_failed" if code != "no_cmake" else code)
    if digest.hexdigest() != sha256:
        os.remove(archive + ".part")
        fail("the %s download is not the file it should be (SHA-256 %s, expected %s): try again; a proxy or antivirus "
             "may have changed it" % (title, digest.hexdigest(), sha256), "download_failed")
    os.replace(archive + ".part", archive)
    shutil.rmtree(unpacked, ignore_errors=True)
    if archive.endswith(".zip"):
        with zipfile.ZipFile(archive) as z:
            z.extractall(unpacked)
    else:
        with tarfile.open(archive) as t:
            if hasattr(tarfile, "data_filter"):
                t.extractall(unpacked, filter="data")
            else:
                t.extractall(unpacked)
    os.remove(archive)
    inner = os.listdir(unpacked)  # CMake's archives hold one folder, Ninja's the program alone
    shutil.rmtree(target, ignore_errors=True)
    source = os.path.join(unpacked, inner[0]) if len(inner) == 1 and os.path.isdir(os.path.join(unpacked, inner[0])) \
        else unpacked
    for attempt in range(6):  # programs just written can be held open for a moment (a virus scanner)
        try:
            os.replace(source, target)
            break
        except PermissionError:
            time.sleep(0.5 * (attempt + 1))
    else:
        shutil.copytree(source, target)
    shutil.rmtree(unpacked, ignore_errors=True)
    for d in [os.path.join(target, sub) for sub in TOOL_BIN_DIRS]:
        for name in names:
            path = os.path.join(d, exe(name))
            if os.path.isfile(path):
                os.chmod(path, 0o755)  # zip keeps no file modes
                if (probe(path) or ()) >= minimum:
                    return path
    fail("the downloaded %s (%s) does not run" % (title, target), code)


def build_tools(env, download=True):
    """The CMake and Ninja the build runs, {"cmake": path, "ninja": path, "cmake_version": (...), ...}: VCS_CMAKE /
    VCS_NINJA when set (checked), else the first good one _tool_dirs holds, else (download=True) a download. Also kept
    in env's VCS_CMAKE / VCS_NINJA, so later calls and child tools take the same. With download=False a missing one is
    None (doctor, --check-deps: nothing is fetched)."""
    found = {}
    for tool, title, names, probe, minimum, downloads in (
            ("cmake", "CMake", ["cmake"], cmake_version, MIN_CMAKE, CMAKE_DOWNLOADS),
            ("ninja", "Ninja", ["ninja", "ninja-build"], ninja_version, MIN_NINJA, NINJA_DOWNLOADS)):
        var = "VCS_" + tool.upper()
        given = env.get(var)
        if given:
            version = probe(given) if os.path.isfile(given) else None
            if not version or version < minimum:
                fail("%s=%s is not a %s %s or newer that runs (%s)" % (var, given, title, _version_text(minimum),
                     "version " + _version_text(version) if version else "not found or doesn't start"), "no_cmake")
            found[tool], found[tool + "_version"] = given, version
            continue
        path, version, skipped = _find_tool(names, probe, minimum, _tool_dirs(env))
        if not download:  # a check (doctor --json, --check-deps): silent, nothing kept
            found[tool], found[tool + "_version"] = path, version
            continue
        for old, old_version in skipped:
            print("[toolchain] skipped %s %s: %s" % (title, old, "version %s, %s needed" % (
                _version_text(old_version), _version_text(minimum)) if old_version else "doesn't run"))
        if not path:
            path = _download_tool(title, downloads, probe, minimum, names)
            version = probe(path)
        print("[toolchain] %s %s: %s" % (title, _version_text(version), path))
        env[var] = path
        found[tool], found[tool + "_version"] = path, version
    return found


def stale_tools(build_dir):
    """True when the CMake or Ninja a build tree was set up with is gone (uninstalled, moved, another build folder): it can neither build nor set itself up again, so it is configured afresh with today's."""
    try:
        with open(os.path.join(build_dir, "CMakeCache.txt"), encoding="utf-8", errors="replace") as f:
            for line in f:
                key, sep, value = line.partition("=")
                if sep and key.split(":")[0] in ("CMAKE_COMMAND", "CMAKE_MAKE_PROGRAM") and value.strip():
                    if not os.path.isfile(value.strip()):
                        return True
    except OSError:
        pass
    return False


# ---- file dates -------------------------------------------------------------------------------------------------
# Files dated after the clock (a zip extracted in a time zone behind the packager's - zip times carry no zone - or a
# clock set back) are newer than anything a build writes: Ninja re-runs CMake for ever ("manifest 'build.ninja' still
# dirty after 100 tries") and doctor.py sees newer sources than the game after every build. The build sets them to now.
FUTURE_SLACK = 60  # seconds: a file written a moment ago on a drive with its own clock (network, FAT) is no problem
_NO_DATE_CHECK = {".git", "build", "generated", "python"}  # ours (written by this machine), or no build input


def future_files(root=ROOT):
    """[(path, seconds ahead)] for the files under `root` dated after now (build folder, generated/, .git and the
    bundled Python not looked at)."""
    now = time.time()
    skip = {os.path.normcase(os.path.abspath(BUILD))}
    found, todo = [], [root]
    while todo:
        try:
            entries = list(os.scandir(todo.pop()))
        except OSError:
            continue
        for e in entries:
            try:
                if e.is_dir(follow_symlinks=False):
                    if not (e.name in _NO_DATE_CHECK and os.path.dirname(e.path) == root) and \
                            os.path.normcase(e.path) not in skip:
                        todo.append(e.path)
                elif e.is_file(follow_symlinks=False):
                    t = e.stat().st_mtime
                    if t > now + FUTURE_SLACK:
                        found.append((e.path, t - now))
            except OSError:
                continue
    return found


def fix_future_files(root=ROOT):
    """Sets the files future_files finds to now, with one line saying so. The number of files that stay in the
    future (could not be changed)."""
    found = future_files(root)
    if not found:
        return 0
    left = 0
    for path, _ in found:
        try:
            os.utime(path, None)
        except OSError:
            left += 1
    path, ahead = max(found, key=lambda f: f[1])
    print("[build] %d %s dated in the future (up to %s ahead, %s): set to now. A zip extracted in a time zone "
          "behind the one it was made in does this; so does a clock set back"
          % (len(found), "file was" if len(found) == 1 else "files were", _ahead(ahead), show(path)))
    if left:
        print("[build] %d of them could not be changed (read-only?): the build may loop - check the PC's clock" % left)
    return left


def _ahead(seconds):
    return "%.1f h" % (seconds / 3600) if seconds >= 3600 else "%d min" % max(1, seconds // 60)


# ---- CMake ------------------------------------------------------------------------------------------------------
def configure(env, force=False, build_dir=BUILD_DIR, defines=None):
    """CMake configure of `build_dir` (first time, when forced, or with `defines`: {"PS2X_LTO": "THIN", ...}). The
    CPU baseline follows this PC (cpu_level): a tree set up for another CPU - or from before PS2X_CPU, i.e. AVX2 - is
    configured again for this one, which rebuilds everything."""
    force = drop_foreign_cache(build_dir, ROOT) or stale_tools(build_dir) or python_changed(build_dir) or force
    level = check_cpu()
    configured = os.path.isfile(os.path.join(build_dir, "build.ninja"))
    cached = cached_value(build_dir, "PS2X_CPU") or "ARM64"
    if not configured or cached != level:
        defines = dict(defines or {}, PS2X_CPU=level)
    # the oldest macOS the game runs on (DECISIONS.md 2026-12-08): a tree set up for an older one is set up again
    if configured and cached_value(build_dir, "CMAKE_OSX_DEPLOYMENT_TARGET") != MACOS_DEPLOYMENT_TARGET:
        print("[build] %s was set up for macOS %s; this port needs %s: setting it up again (everything is rebuilt)"
              % (show(build_dir), cached_value(build_dir, "CMAKE_OSX_DEPLOYMENT_TARGET"), MACOS_DEPLOYMENT_TARGET))
        force = True
    if configured and not force and not defines:
        return
    cmd = ["cmake", "-S", ROOT, "-B", build_dir, "-G", "Ninja", "-DCMAKE_BUILD_TYPE=Release", "-DPS2X_ENABLE_AGRESSIVE_LOGS=OFF"]
    cmd += ["-D%s=%s" % (k, v) for k, v in (defines or {}).items()]
    cmd += compiler_defines(env) + deps_defines() + python_defines()
    if os.path.normcase(os.path.abspath(build_dir)) == os.path.normcase(BUILD_DIR):
        cmd.append("-DVCS_GAME_DIR=" + BUILD.replace(os.sep, "/"))  # vcs at the top of the build folder
    print("[build] configuring " + show(build_dir) + "".join(" %s=%s" % kv for kv in (defines or {}).items()))
    stage("configure", "Configuring the build (CMake)")
    log = os.path.join(BUILD, "configure.log")
    if run_with_progress(cmd, log, "[build] configure", env=env) != 0:
        print(tail(log, 30))
        fail("CMake configure failed (full log: %s)" % show(log), configure_failure(log), log)


def drop_foreign_cache(build_dir, source):
    """A build tree configured from another copy of the source (a build folder reused - tools/build_dir.py - or a
    moved source folder) makes CMake stop ("does not match the source used to generate cache"): its cache goes, and
    the tree is set up again (Ninja then rebuilds what changed). True when that happened."""
    cache = os.path.join(build_dir, "CMakeCache.txt")
    home = None
    try:
        with open(cache, encoding="utf-8", errors="replace") as f:
            for line in f:
                if line.startswith("CMAKE_HOME_DIRECTORY:"):
                    home = line.partition("=")[2].strip()
                    break
    except OSError:
        return False
    if not home or os.path.normcase(os.path.abspath(home)) == os.path.normcase(os.path.abspath(source)):
        return False
    print("[build] %s was set up from another source folder (%s): setting it up again" % (show(build_dir), home))
    os.remove(cache)
    shutil.rmtree(os.path.join(build_dir, "CMakeFiles"), ignore_errors=True)
    return True


DEPS_DIR = os.path.join(ROOT, "deps")


def deps_defines(deps_dir=DEPS_DIR):
    """A release carries the sources CMake would download (deps/, made by tools/deps.py): each folder there replaces
    its FetchContent download (FETCHCONTENT_SOURCE_DIR_<NAME>) - no git, no internet. Nothing when deps/ is absent: a
    clone downloads as before."""
    if not os.path.isdir(deps_dir):
        return []
    defines = []
    for name in sorted(os.listdir(deps_dir)):
        path = os.path.join(deps_dir, name)
        if os.path.isdir(path):
            defines.append("-DFETCHCONTENT_SOURCE_DIR_%s=%s" % (name.upper(), path.replace(os.sep, "/")))
    if os.path.isfile(os.path.join(deps_dir, "manifest.json")):  # complete (tools/deps.py fetch): never download
        defines.append("-DFETCHCONTENT_FULLY_DISCONNECTED=ON")
    return defines


def python_defines():
    """The Python running this one for CMake's find_package(Python3): the build runs tools/shaders.py to turn the
    committed MSL into headers. Left to itself CMake may find another (Homebrew's) than the one that runs the tools
    (0.2.1's configure once stopped at "Could NOT find Python3": issues 67-70, 73)."""
    return ["-DPython3_EXECUTABLE=" + sys.executable.replace(os.sep, "/")] if sys.executable else []


def python_changed(build_dir):
    """A configured tree whose CMake cache has another Python than this one (or none: set up before 0.2.1's shader
    step, or by a configure that failed to find one) - configured again so the build's shader step runs with this."""
    if not sys.executable or not os.path.isfile(os.path.join(build_dir, "build.ninja")):
        return False
    cached = cached_value(build_dir, "Python3_EXECUTABLE")
    same = bool(cached) and os.path.normcase(os.path.normpath(cached)) == os.path.normcase(os.path.normpath(sys.executable))
    if not same:
        print("[build] %s: CMake set up %s; using this one (%s)" % (
            show(build_dir), "with another Python (%s)" % cached if cached else "without a Python", sys.executable))
    return not same


def configure_failure(log):
    """The launcher's name for why a configure failed, read from its log."""
    text = tail(log, 200).lower()
    if "no space left" in text or "not enough space" in text:
        return "disk_full"
    if any(w in text for w in ("failed to clone", "could not resolve host", "unable to access", "download failed",
                               "couldn't connect", "timed out", "could not find git", "git_executable")):
        return "download_failed"
    return "configure_failed"


def compiler_defines(env):
    """-DCMAKE_C(XX)_COMPILER for a fresh build tree (Apple's clang, by full path) and build_tools' Ninja
    (CMAKE_MAKE_PROGRAM: by name it would be looked up on PATH)."""
    ninja = ["-DCMAKE_MAKE_PROGRAM=" + build_tools(env)["ninja"].replace(os.sep, "/")]
    return macos_compiler_defines() + ninja


# ---- macOS: the Command Line Tools ------------------------------------------------------------------------------
# Apple's clang, linker (ld64), make, git and python3 come with the Command Line Tools (or Xcode); nothing else is
# installed: CMake / Ninja are downloaded (DECISIONS.md 2026-11-12); the Metal shaders are committed MSL (2026-11-27).
# Apple clang 17 is LLVM 19 (preserve_none on arm64); CMakeLists.txt checks the attribute itself.
MIN_APPLE_CLANG = 17
CLT_INSTALL = ["xcode-select", "--install"]


def macos_developer_dir():
    """The active developer folder (Command Line Tools or Xcode), None when there is none: without one /usr/bin/clang,
    git and python3 are stubs that open Apple's installer."""
    try:
        r = subprocess.run(["xcode-select", "-p"], capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.SubprocessError):
        return None
    path = r.stdout.strip()
    return path if r.returncode == 0 and path and os.path.isdir(path) else None


def xcrun_find(tool):
    """The full path of a developer tool (clang, llvm-profdata...) through xcrun, None when absent."""
    if not macos_developer_dir():
        return None
    try:
        r = subprocess.run(["xcrun", "-f", tool], capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.SubprocessError):
        return None
    path = r.stdout.strip()
    return path if r.returncode == 0 and os.path.isfile(path) else None


def macos_missing():
    """What the macOS build lacks: [(label, command)], empty when the Command Line Tools are there with a new enough
    clang."""
    clang = xcrun_find("clang")
    if not clang:
        return [("Xcode Command Line Tools", " ".join(CLT_INSTALL))]
    if clang_version(clang) < MIN_APPLE_CLANG:
        return [("Apple clang %d or newer (Xcode 16.3 / its Command Line Tools)" % MIN_APPLE_CLANG,
                 "softwareupdate --list   (then install the newest Command Line Tools)")]
    return []


def macos_compiler_defines():
    """Apple's clang / clang++ by full path, and macOS 26 as the oldest system the build runs on."""
    missing = macos_missing()
    if missing:
        fail("%s not found: run %s" % (missing[0][0], missing[0][1]), "no_clt")
    clang, clangxx = xcrun_find("clang"), xcrun_find("clang++")
    return ["-DCMAKE_C_COMPILER=" + clang, "-DCMAKE_CXX_COMPILER=" + clangxx, "-DCMAKE_OSX_ARCHITECTURES=arm64",
            "-DCMAKE_OSX_DEPLOYMENT_TARGET=" + MACOS_DEPLOYMENT_TARGET]


MACOS_DEPLOYMENT_TARGET = "26.0"  # the user's decision, 2026-12-08: the installer's floor (SwiftUI), the game's too


def llvm_profdata(env):
    """The llvm-profdata that matches the compiler (PGO): Apple's, through xcrun."""
    return xcrun_find("llvm-profdata") or "llvm-profdata"


_INTERESTING = re.compile(r"error|FAILED|Linking|warning: unused")


_NINJA_STEP = re.compile(r"^\[(\d+)/(\d+)\] (\S+)")


class _GameLink:
    """The game's link as a step of its own: with ThinLTO it takes minutes after the last compile, while Ninja's count
    stands at its last step or two. Ninja prints a step when it ends, so the start comes from a file the link touches
    first (PRE_LINK in ps2xRuntime/CMakeLists.txt); the time it takes is guessed from the last link of the same kind
    (link_times.json in the build folder; ThinLTO's cache makes a relink after a small change shorter than that)."""

    def __init__(self, progress, build_dir, kind, title):
        self.progress, self.kind, self.title = progress, kind, title
        self.marker = os.path.join(build_dir, "game_link.started")
        self.times_path = os.path.join(build_dir, "link_times.json")
        self.start = None
        try:
            os.remove(self.marker)
        except OSError:
            pass
        try:
            with open(self.times_path, encoding="utf-8") as f:
                self.times = json.load(f)
        except (OSError, ValueError):
            self.times = {}
        last = self.times.get(kind) if isinstance(self.times, dict) else None
        self.expected = last if isinstance(last, (int, float)) and last > 0 else None

    def poll(self):
        if self.start is None:
            try:
                self.start = min(os.path.getmtime(self.marker), time.time())  # the poll sees it up to a second late
            except OSError:
                return
            stage("link", self.title)
            self.progress.events = False
            self.progress.step_eta = False
            self.progress.message("[build] %s%s" % (self.title[0].lower() + self.title[1:], ", %s the last time" %
                                                    _duration(self.expected) if self.expected else ""))
        elapsed = time.time() - self.start
        left = self.expected - elapsed if self.expected else 0
        self.progress.update(note="linking" + (", ~%s left" % _duration(left) if left >= 1 else ""))
        with self.progress.lock:
            if self.expected:  # the time as the step's progress, held short of the end until the link is done
                event(progress=int(min(elapsed, self.expected * 0.99)), total=max(1, int(self.expected)),
                      eta=int(left) if left >= 1 else None, note="linking")
            else:
                event(progress=0, total=0, eta=None, note="linking")

    def finish(self):
        if self.start is None:
            return
        self.times[self.kind] = round(time.time() - self.start)
        try:
            with open(self.times_path, "w", encoding="utf-8") as f:
                json.dump(self.times, f)
        except OSError:
            pass


def cmake_build(env, target, log_name, verbose=False, build_dir=BUILD_DIR, link=None):
    """Builds `target` under a progress line (Ninja's [done/total]); prints errors and link steps (everything with
    verbose). link=(kind, title): the game's link becomes a stage of its own (_GameLink). False on failure."""
    log = os.path.join(BUILD, log_name)
    os.makedirs(BUILD, exist_ok=True)
    cmd = resolve(["cmake", "--build", build_dir, "--target", target], env)
    with open(log, "w", encoding="utf-8") as f, Progress("[build] " + target) as progress:
        game_link = _GameLink(progress, build_dir, *link) if link else None
        if game_link:
            progress.poll = game_link.poll
        proc = subprocess.Popen(cmd, cwd=ROOT, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
        for line in proc.stdout:
            f.write(line)
            step = _NINJA_STEP.match(line)
            if step:
                verb = step.group(3)
                progress.update(int(step.group(1)), int(step.group(2)),
                                "linking" if verb == "Linking" else "compiling" if verb == "Building" else "")
            if verbose or (_INTERESTING.search(line) and "Wdeprecated" not in line):
                progress.message(line)
        ok = proc.wait() == 0
        progress.poll = None
    if ok and game_link:
        game_link.finish()
    if ok:
        print(progress.summary() if progress.total else "[build] %s up to date" % target)
    else:
        print(f"[build] {target} failed (full log: {show(log)})")
        code = build_failure(log)
        if code == "file_dates":
            print("[build] Ninja kept finding files newer than its own: some are dated after the PC's clock. Check the "
                  "clock and time zone, then build again (files in the folder dated in the future are set to now)")
        event(error=code, message=f"building {target} failed", log=show(log).replace(os.sep, "/"))
    return ok


def build_failure(log):
    """The launcher's name for why a build failed, read from its log."""
    text = tail(log, 400).lower()
    if "no space left" in text or "not enough space" in text or "disk full" in text:
        return "disk_full"
    if "file name too long" in text or "filename too long" in text or "path too long" in text:
        return "path_too_long"
    if "being used by another process" in text or "permission denied" in text or "access is denied" in text:
        return "file_locked"
    if "out of memory" in text or "bad_alloc" in text or "not enough memory" in text:
        return "out_of_memory"
    if "still dirty after" in text:
        return "file_dates"  # Ninja re-running CMake for ever: files dated in the future (fix_future_files)
    return "build_failed"
