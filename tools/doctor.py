#!/usr/bin/env python3
"""Is everything ready to build and play? The checks the launcher shows as its steps, for people too.

    python tools/doctor.py              a readable report
    python tools/doctor.py --json       the same as JSON (the launcher reads this)
    python tools/doctor.py --iso PATH   check that disc instead of the one the build would find

Checks: the folder (where the game is built: write access, synced / network folders, free space), the memory, the
processor (Apple Silicon - toolchain.cpu_level; an Intel Mac can't run this port), the compiler (Apple's Command Line
Tools), git when the dependencies aren't bundled (deps/), the disc (tools/vcs_disc.py check), and the state of the
build: whether generated/ is current (recompile.py's stamp) and whether build/vcs matches the source
(build/build_info.json, file times). "next" says what to do: disc, tools, build or play. Nothing here changes anything.
"""
import argparse
import json
import os
import shutil
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import toolchain as tc  # noqa: E402

GB = 1 << 30
# A release folder after its first build: 1.13 GB (build/ 0.75, generated/ 0.20, deps/ 0.12, python/ 0.02; measured
# 2026-10-30, docs/LAUNCHER.md). 3 GB leaves room for the recompile's second copy of generated/, the compiler's
# temporary files and a PGO build.
NEED_FREE = 3 * GB
NEED_RAM = 8 * GB  # a unity batch of generated code takes up to ~2 GB to compile, several run at once


def existing(path):
    """`path`, or its nearest folder that exists (a build folder not made yet)."""
    path = os.path.abspath(path)
    while not os.path.exists(path) and os.path.dirname(path) != path:
        path = os.path.dirname(path)
    return path


def place_warnings(path, what):
    """What makes `path` a poor place to build: [{code, message}]. `what` names it in the messages ("the folder", "the
    build folder")."""
    warnings = []

    def warn(code, message):
        warnings.append({"code": code, "message": message})

    low = os.path.abspath(path).lower()
    home = os.path.expanduser("~").lower()
    synced = ("/library/mobile documents/", "/library/cloudstorage/", "/dropbox/", "/google drive/", "/onedrive")
    if any(name in low + "/" for name in synced):
        warn("synced", "%s is synced to the cloud (iCloud Drive, Dropbox...): the build writes thousands of files and "
                       "syncing slows it down or locks files mid-build" % what)
    if low.startswith("/volumes/") and not low.startswith(home):
        try:
            if os.statvfs(existing(path)).f_flag & getattr(os, "ST_LOCAL", 0x1000) == 0:
                warn("network", "%s is on a network volume: building there is very slow. Use a local drive" % what)
        except OSError:
            pass
    try:
        path.encode("ascii")
    except UnicodeEncodeError:
        warn("non_ascii", "%s's path has non-English letters; some build tools don't handle them" % what)
    if not os.access(existing(path), os.W_OK):
        warn("read_only", "%s can't be written to" % what)
    return warnings


def check_folder():
    """The source folder and the build folder (tc.BUILD: build/ here, or one chosen elsewhere - tools/build_dir.py).
    The space a build needs is on the build folder's drive; generated/ (~0.2 GB) stays in the source folder."""
    root, build = tc.ROOT, tc.BUILD
    custom = os.path.normcase(build) != os.path.normcase(tc.DEFAULT_BUILD)
    warnings = place_warnings(root, "the folder")
    if custom:
        warnings += [w for w in place_warnings(build, "the build folder") if w["code"] != "long_path" or len(build) > 60]
    free = shutil.disk_usage(existing(build)).free
    built = os.path.isfile(tc.VCS_EXE)
    need = NEED_FREE
    if free < (need // 4 if built else need):
        warnings.append({"code": "disk_space", "message": "%.1f GB free on the build folder's drive; a build needs "
                                                           "about %d GB" % (free / GB, round(need / GB))})
    if custom and shutil.disk_usage(existing(root)).free < GB // 2:
        warnings.append({"code": "disk_space", "message": "less than 0.5 GB free on the source folder's drive: the "
                                                           "recompiled code (0.2 GB) is kept there"})
    future = tc.future_files()
    if future:
        path, ahead = max(future, key=lambda f: f[1])
        warnings.append({"code": "future_files", "message": "%d %s dated after the Mac's clock (up to %.1f h, %s): the "
                                                             "build sets them to now. Check the clock and time zone if "
                                                             "this keeps coming back" % (
                                                                 len(future), "file is" if len(future) == 1 else
                                                                 "files are", ahead / 3600, tc.show(path))})
    return {"path": root, "build": build, "build_custom": custom, "free_bytes": free, "need_bytes": need,
            "warnings": warnings}


def total_ram():
    try:
        return os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES")
    except (ValueError, OSError, AttributeError):
        return 0


def check_cpu():
    """The processor: Apple Silicon (any M-series chip; the build targets the M1's baseline). An Intel Mac is not ok
    (code cpu_unsupported)."""
    level = tc.cpu_level()
    name = tc.cpu_name()
    if level is None:
        return {"name": name, "level": "", "ok": False, "code": "cpu_unsupported",
                "message": "%s is an Intel processor: this port is for Apple Silicon Macs (M1 or newer)" % (
                    name or "this processor")}
    return {"name": name, "level": level, "ok": True, "code": "ok",
            "message": "%s: built for %s" % (name or "processor", tc.CPU_TEXT[level])}


def check_compiler():
    """Apple's Command Line Tools (clang, ld64, make, git, python3): installed, or what is missing and the command
    that installs them (code no_clt). CMake / Ninja never stop a build: it downloads them when none is found."""
    missing = tc.macos_missing()
    if not missing:
        clang = tc.xcrun_find("clang")
        return {"ok": True, "code": "ok", "toolchain": "apple",
                "message": "Apple clang %d (%s)" % (tc.clang_version(clang), tc.macos_developer_dir())}
    return {"ok": False, "code": "no_clt", "toolchain": "apple", "missing": [label for label, _ in missing],
            "command": " ".join(tc.CLT_INSTALL), "message": missing[0][0] + " not installed"}


def check_downloads():
    bundled = os.path.isdir(tc.DEPS_DIR)
    git = shutil.which("git")
    ok = bundled or bool(git)
    return {"bundled": bundled, "git": git or "", "ok": ok,
            "message": "dependencies bundled (deps/)" if bundled else "git found: the first build downloads the "
                       "dependencies" if git else "git not found: the first build needs it to download the dependencies "
                       "(https://git-scm.com), or use a release, which bundles them"}


def check_disc(given):
    import vcs_disc
    try:
        iso = tc.find_iso(given) if given else _quiet_find_iso()
    except SystemExit:
        iso = given
    if not iso:
        return {"ok": False, "code": "no_disc", "path": "", "message": "no disc image chosen"}
    return dict(vcs_disc.check(iso), path=os.path.abspath(iso))


def _quiet_find_iso():
    try:
        return tc.find_iso(None)
    except SystemExit:
        return None


# what the game's build depends on, besides generated/ (recompile.py's stamp covers that): newer files here than
# build/vcs mean a build is due. Only these folders, so the check stays fast.
BUILD_INPUTS = ["src", "third_party/PS2Recomp/ps2xRuntime", "third_party/PS2Recomp/ps2xIOP", "CMakeLists.txt"]


def newest_input():
    newest, which = 0.0, ""
    for rel in BUILD_INPUTS:
        path = os.path.join(tc.ROOT, rel)
        if os.path.isfile(path):
            entries = [path]
        else:
            entries = (os.path.join(d, f) for d, _, names in os.walk(path) for f in names)
        for f in entries:
            try:
                t = os.path.getmtime(f)
            except OSError:
                continue
            if t > newest:
                newest, which = t, f
    return newest, which


def check_build(cpu_level=None):
    import recompile
    source = tc.source_version()
    why_recompile = recompile.why_recompile()
    exe = tc.VCS_EXE
    info = None
    try:
        with open(os.path.join(tc.BUILD, "build_info.json"), encoding="utf-8") as f:
            info = json.load(f)
    except (OSError, ValueError):
        pass
    reasons = []
    if not os.path.isfile(exe):
        reasons.append("the game hasn't been built yet")
    else:
        if why_recompile:
            reasons.append(why_recompile)
        if not info:
            reasons.append("no build/build_info.json (built before the launcher existed)")
        elif info.get("source") != source:
            reasons.append("the source changed since the last build")
        else:
            stamp = recompile.read_stamp() or {}
            if info.get("generated_inputs") != stamp.get("inputs", ""):
                reasons.append("the generated code changed since the last build")
        # built for another processor (a build folder from elsewhere)
        built_for = (info or {}).get("cpu") or "ARM64"
        if cpu_level and built_for != cpu_level:
            reasons.append("the game was built for %s processors; this Mac's is %s" % (
                tc.CPU_TEXT.get(built_for, built_for), tc.CPU_TEXT.get(cpu_level, cpu_level)))
        newest, which = newest_input()
        if newest > os.path.getmtime(exe) + 2:
            reasons.append("newer source files than the game (%s)" % tc.show(which))
    return {"exe": tc.show(exe), "built": os.path.isfile(exe), "info": info, "source": source,
            "recompile": why_recompile or "", "current": not reasons, "reasons": reasons}


def run(given_iso):
    report = {"root": tc.ROOT, "python": {"version": sys.version.split()[0], "path": sys.executable, "bundled": False}}
    report["folder"] = check_folder()
    ram = total_ram()
    report["memory"] = {"bytes": ram, "ok": ram == 0 or ram >= NEED_RAM - GB // 2,
                        "message": "%.0f GB" % (ram / GB) if ram >= NEED_RAM - GB // 2 else
                        "%.0f GB of memory: the build may run out; close other programs while it runs" % (ram / GB)}
    report["cpu"] = check_cpu()
    report["compiler"] = check_compiler()
    report["downloads"] = check_downloads()
    report["disc"] = check_disc(given_iso)
    report["build"] = check_build(report["cpu"]["level"] or None)
    if not report["cpu"]["ok"]:
        nxt = "cpu"
    elif not report["disc"]["ok"]:
        nxt = "disc"
    elif not report["build"]["current"] and (not report["compiler"]["ok"] or not report["downloads"]["ok"]):
        nxt = "tools"
    elif not report["build"]["current"]:
        nxt = "build"
    else:
        nxt = "play"
    report["next"] = nxt
    return report


def show(report):
    def line(ok, title, message):
        print("  [%s] %-10s %s" % ("ok" if ok else "!!" if ok is False else "--", title, message))

    print("doctor: " + report["root"])
    folder = report["folder"]
    line(not folder["warnings"], "folder", "%.1f GB free" % (folder["free_bytes"] / GB))
    for w in folder["warnings"]:
        print("               - " + w["message"])
    line(report["memory"]["ok"], "memory", report["memory"]["message"])
    line(report["cpu"]["ok"], "processor", report["cpu"]["message"])
    line(report["compiler"]["ok"], "compiler", report["compiler"]["message"])
    line(report["downloads"]["ok"], "downloads", report["downloads"]["message"])
    disc = report["disc"]
    line(disc["ok"], "disc", disc["message"] + (" (%s)" % disc["path"] if disc.get("path") else ""))
    build = report["build"]
    line(build["current"], "game", "built and current (%s)" % (build["info"] or {}).get("opt", "?") if build["current"]
         else "; ".join(build["reasons"]))
    advice = {"cpu": "this processor can't run the game",
              "disc": "choose your disc: python3 tools/build.py --recompile \"path/to/your.iso\" (or the launcher)",
              "tools": "install what's missing above: " + " ".join(tc.CLT_INSTALL),
              "build": "python tools/build.py --recompile-if-needed",
              "play": "start %s (or the launcher)" % tc.show(tc.VCS_EXE)}
    print("next: " + advice[report["next"]])


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--json", action="store_true", help="print the report as JSON")
    ap.add_argument("--iso", help="the disc image to check (default: the one the build would use)")
    a = ap.parse_args()
    report = run(a.iso)
    if a.json:
        print(json.dumps(report))
    else:
        show(report)


if __name__ == "__main__":
    main()
