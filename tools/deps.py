#!/usr/bin/env python3
"""The open-source libraries the build downloads, bundled so a release builds without git or internet.

    python3 tools/deps.py list           what the build fetches (read from the CMake files)
    python3 tools/deps.py fetch [DIR]    each one into DIR (default deps/): a shallow clone at its pin without .git;
                                         DIR/manifest.json records the pins
    python3 tools/deps.py check [DIR]    is DIR complete and at this source's pins? (exit 0 / 1)
(FFmpeg was one until 2026-11-26; zlib, the recompiler's libraries and the shader compilers until 2026-11-27; the
Windows / Linux builds' own until 2026-12-08: DECISIONS.md.)

With deps/ in the repository root, toolchain.configure points CMake at it (FETCHCONTENT_SOURCE_DIR_<NAME>,
FETCHCONTENT_FULLY_DISCONNECTED): nothing is downloaded. tools/release.py runs `fetch` into the release.
The pins stay in the CMake files; this reads them, so there is one list.
"""
import argparse
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import toolchain as tc  # noqa: E402

# the CMake files with FetchContent_Declare that the build of the game and the recompiler uses (not ps2xStudio, which
# is off; not ps2xAnalyzer, off since 2026-11-27 (VCS_BUILD_ANALYZER)): the platform layer's libraries, the
# recompiler's, sse2neon (the SSE code through NEON). The shader compilers (tools/shader_tools.py) only serve
# tools/shaders.py, which a player never runs: not bundled. The launcher downloads nothing.
CMAKE_FILES = [
    "src/platform/CMakeLists.txt",
    "third_party/PS2Recomp/ps2xRecomp/CMakeLists.txt",
    "third_party/PS2Recomp/CMakeLists.txt",
]
PLATFORM = "macos"  # what manifest.json says (older ones: windows / linux / macos)


def declared():
    """[{name, repo, tag}] of every FetchContent_Declare the build uses."""
    deps = {}
    for rel in CMAKE_FILES:
        with open(os.path.join(tc.ROOT, rel), encoding="utf-8") as f:
            text = re.sub(r"#[^\n]*", "", f.read())  # comments may hold parentheses
        for m in re.finditer(r"FetchContent_Declare\(\s*(\w+)([^)]*)\)", text):
            name, body = m.group(1), m.group(2)
            repo = re.search(r"GIT_REPOSITORY\s+\"?([^\s\"]+)", body)
            tag = re.search(r"GIT_TAG\s+\"?([^\s\"]+)", body)
            if not repo or not tag:
                tc.fail("%s: %s has no GIT_REPOSITORY / GIT_TAG - tools/deps.py can't bundle it" % (rel, name))
            dep = {"name": name, "repo": repo.group(1), "tag": tag.group(1)}
            other = deps.get(name.lower())
            if other and (other["repo"], other["tag"]) != (dep["repo"], dep["tag"]):
                tc.fail("%s is pinned twice, differently: %s %s and %s %s (%s)" % (name, other["repo"], other["tag"],
                                                                                dep["repo"], dep["tag"], rel))
            deps[name.lower()] = dep
    return sorted(deps.values(), key=lambda d: d["name"].lower())


def _remove_tree(path):
    def writable(func, p, _):
        os.chmod(p, stat.S_IWRITE)  # git's pack files are read-only
        func(p)
    shutil.rmtree(path, onerror=writable)


def _move(src, dst):
    """A folder renamed; files just written can be held open for a moment (a virus scanner): retry, then copy."""
    for attempt in range(6):
        try:
            os.replace(src, dst)
            return
        except PermissionError:
            time.sleep(0.5 * (attempt + 1))
    shutil.copytree(src, dst)
    _remove_tree(src)


def fetch(out_dir):
    deps = declared()
    os.makedirs(out_dir, exist_ok=True)
    manifest = {"platform": PLATFORM, "deps": deps}
    for i, dep in enumerate(deps):
        target = os.path.join(out_dir, dep["name"])
        tc.stage("dep_" + dep["name"], "Fetching " + dep["name"])
        tc.event(progress=i, total=len(deps), eta=None, note=dep["name"])
        if os.path.isdir(target):
            _remove_tree(target)
        print("[deps] %s %s (%s)" % (dep["name"], dep["tag"], dep["repo"]))
        cmd = ["git", "-c", "advice.detachedHead=false", "clone", "--quiet", "--depth", "1", "--branch", dep["tag"],
               dep["repo"], target]
        if subprocess.run(cmd).returncode != 0:
            tc.fail("git clone of %s %s failed" % (dep["repo"], dep["tag"]), "download_failed")
        _remove_tree(os.path.join(target, ".git"))
    # what an older fetch left that the build no longer uses: FFmpeg's archive (until 2026-11-26), the libraries that
    # went on 2026-11-27 (zlib, the recompiler's) - else a release would bundle them still
    names = {d["name"] for d in deps}
    for name in os.listdir(out_dir):
        path = os.path.join(out_dir, name)
        if name.startswith("ffmpeg-") and name.endswith((".zip", ".tar.xz")):
            os.remove(path)
        elif os.path.isdir(path) and name not in names:
            print("[deps] %s: no longer used, removed" % name)
            _remove_tree(path)
    with open(os.path.join(out_dir, "manifest.json"), "w", encoding="utf-8") as f:
        json.dump(manifest, f, indent=1)
    print("[deps] %d libraries in %s" % (len(deps), out_dir))
    tc.event(result="ok", dir=os.path.abspath(out_dir))


def check(out_dir):
    """Problems with out_dir against this source's pins ([] = complete)."""
    deps = declared()
    try:
        with open(os.path.join(out_dir, "manifest.json"), encoding="utf-8") as f:
            manifest = json.load(f)
    except (OSError, ValueError):
        return ["no manifest.json (not made by tools/deps.py fetch)"]
    if manifest.get("platform", "windows") != PLATFORM:  # older manifests: Windows
        return ["made for %s, not %s" % (manifest.get("platform", "windows"), PLATFORM)]
    have = {(d["name"], d["repo"], d["tag"]) for d in manifest.get("deps", [])}
    problems = ["%s %s missing or at another pin" % (d["name"], d["tag"]) for d in deps
                if (d["name"], d["repo"], d["tag"]) not in have or not os.path.isdir(os.path.join(out_dir, d["name"]))]
    names = {d["name"] for d in deps}
    problems += ["%s is no longer used" % n for n in sorted(os.listdir(out_dir))
                 if os.path.isdir(os.path.join(out_dir, n)) and n not in names]
    return problems  # (an older manifest's "ffmpeg" entry is ignored: nothing uses it)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("list")
    for name in ("fetch", "check"):
        p = sub.add_parser(name)
        p.add_argument("dir", nargs="?", default=tc.DEPS_DIR)
    a = ap.parse_args()
    if a.cmd == "list":
        for d in declared():
            print("%-22s %-28s %s" % (d["name"], d["tag"], d["repo"]))
    elif a.cmd == "fetch":
        fetch(a.dir)
    else:
        problems = check(a.dir)
        for p in problems:
            print("[deps] " + p)
        print("[deps] " + ("complete" if not problems else "incomplete") + ": " + a.dir)
        sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
