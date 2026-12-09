#!/usr/bin/env python3
"""Make a release: the macOS disk image - the source, the launcher and the libraries, everything but the game.

    python3 tools/release.py [--ref TAG | --worktree] [--version X] [--launcher APP] [--out DIR]

    --ref TAG       the source at a tag or commit (git archive; default HEAD)
    --worktree      the working tree as it is, uncommitted files included (tracked + untracked, not ignored) - tests
    --version X     the release's number (default: VERSION in the repository; a version tag must match it)
    --launcher APP  a VCSLauncher.app built elsewhere (CI); default: python3 tools/build.py --launcher

Writes build/dist/VCS-Recomp-<version>-macos-arm64.dmg and its .sha256 (docs/MACOS.md): a disk image that opens as
a Finder window with VCSLauncher.app next to a link to Applications, to drag it there (tools/dmg.py; DECISIONS.md
2026-11-14). The app is signed ad-hoc (DECISIONS.md 2026-11-12), with the release's files in
Contents/Resources/release - the source, VERSION, RELEASE.json (version, repository, file list for tools/update.py),
deps/ (tools/deps.py fetch), licences; no Python (the Command Line Tools' is used). The launcher copies them at start
to ~/Library/Application Support/VCSRecomp/install and builds the game there. Never game code or data (DECISIONS.md,
source-only): every file is checked first - no disc images, no PS2 executables (MIPS ELF), nothing from generated/,
build/ or the Ghidra project - and the release stops if one is. The image is checked once made: mounted, the app's
signature verified inside it, the link and the window's layout there.
"""
import argparse
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import deps  # noqa: E402
import dmg  # noqa: E402
import toolchain as tc  # noqa: E402

DIST = os.path.join(tc.BUILD, "dist")
CACHE = os.path.join(DIST, "cache")
FORBIDDEN_DIRS = ("generated/", "build/", "ghidra/project/", "ghidra/export/", "mc0/", "mc1/")
FORBIDDEN_NAME = re.compile(r"(?i)(\.iso|\.gzf|\.chd|\.cso|\.cue)$|(^|/)(SLUS|SLES|SCUS|SLPM|SLPS)_\d{3}\.\d{2}")


def git(*args, **kw):
    return subprocess.run(["git", "-C", tc.ROOT] + list(args), check=True, capture_output=True, **kw).stdout


def repository():
    """owner/name of origin on GitHub ("" when not)."""
    try:
        url = git("remote", "get-url", "origin", text=True).strip()
    except (subprocess.CalledProcessError, OSError):
        return ""
    m = re.search(r"github\.com[:/]([^/]+/[^/.]+?)(\.git)?$", url)
    return m.group(1) if m else ""


def copy_source(stage, ref, worktree):
    if worktree:
        names = git("ls-files", "-z", "--cached", "--others", "--exclude-standard").split(b"\0")
        for name in filter(None, (n.decode("utf-8") for n in names)):
            src = os.path.join(tc.ROOT, name)
            if not os.path.isfile(src):
                continue  # deleted in the working tree
            dst = os.path.join(stage, name)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copy2(src, dst)
        return
    data = git("archive", "--format=tar", ref)
    with tarfile.open(fileobj=io.BytesIO(data)) as t:
        t.extractall(stage, filter="data")


def build_launcher():
    exe = os.path.join(tc.ROOT, "VCSLauncher.app")
    if subprocess.run([sys.executable, tc.tool("build.py"), "--launcher"]).returncode != 0:
        tc.fail("the launcher didn't build")
    return exe


def bundle_deps(stage):
    cached = os.path.join(CACHE, "deps-macos")
    if deps.check(cached):
        if os.path.isdir(cached):
            shutil.rmtree(cached, onerror=lambda f, p, _: (os.chmod(p, 0o666), f(p)))
        deps.fetch(cached)
    # a cache fetched before 2026-11-26 still holds FFmpeg's archive, which no build uses now
    shutil.copytree(cached, os.path.join(stage, "deps"), ignore=shutil.ignore_patterns("ffmpeg-*.zip", "ffmpeg-*.tar.xz"))


def licenses(stage):
    """THIRD_PARTY_LICENSES.txt from the bundled libraries' own licence files."""
    parts = []
    for base in sorted(os.listdir(os.path.join(stage, "deps"))):
        folder = os.path.join(stage, "deps", base)
        if not os.path.isdir(folder):
            continue
        for f in sorted(os.listdir(folder)):
            if re.match(r"(?i)(license|licence|copying)(\.(txt|md|rst))?$", f):
                with open(os.path.join(folder, f), encoding="utf-8", errors="replace") as fh:
                    parts.append("=" * 78 + "\n%s (deps/%s/%s)\n" % (base, base, f) + "=" * 78 + "\n" + fh.read())
    with open(os.path.join(stage, "THIRD_PARTY_LICENSES.txt"), "w", encoding="utf-8") as f:
        f.write("The libraries and tools bundled with this release, under their own licences. The project itself is "
                "GPL-3.0 (LICENSE).\n\n" + "\n\n".join(parts))


def guard(stage):
    """Every file checked for game code or data; the release stops at the first."""
    problems = []
    for d, _, files in os.walk(stage):
        for f in files:
            path = os.path.join(d, f)
            rel = os.path.relpath(path, stage).replace(os.sep, "/")
            if any(rel.startswith(p) for p in FORBIDDEN_DIRS) or FORBIDDEN_NAME.search(rel):
                problems.append(rel + ": a game file's name or folder")
                continue
            size = os.path.getsize(path)
            if size > 200 << 20:
                problems.append(rel + ": %d MB, larger than anything a release carries" % (size >> 20))
                continue
            with open(path, "rb") as fh:
                head = fh.read(20)
            if head[:4] == b"\x7fELF" and len(head) >= 20 and int.from_bytes(head[18:20], "little") == 8:
                problems.append(rel + ": a MIPS ELF (a PS2 executable)")
            elif head[:6] == b"\x01CD001" or (size > 32768 + 6 and _iso_at(path)):
                problems.append(rel + ": a disc image")
    if problems:
        for p in problems:
            print("[release] REFUSED " + p)
        tc.fail("game files in the release (above): nothing was written", "release_refused")


def _iso_at(path):
    with open(path, "rb") as fh:
        fh.seek(16 * 2048)
        return fh.read(6) == b"\x01CD001"


def self_test_app(app):
    """The app as a player starts it: it copies its files into a fresh install folder, then checks itself (the scripts
    there, the Command Line Tools' Python running them, doctor.py's answer, Metal offscreen)."""
    folder = os.path.join(DIST, "selftest-install")
    shutil.rmtree(folder, ignore_errors=True)
    out = os.path.join(DIST, "selftest.txt")
    env = dict(os.environ, VCS_INSTALL_DIR=folder)
    code = subprocess.run([os.path.join(app, "Contents", "MacOS", "VCSLauncher"), "--self-test", "--out", out],
                          env=env).returncode
    report = "(no output)"
    if os.path.isfile(out):
        with open(out, encoding="utf-8", errors="replace") as f:
            report = f.read()
        os.remove(out)
    for line in report.splitlines():
        print("[release]   " + line)
    shutil.rmtree(folder, ignore_errors=True)
    if code != 0:
        tc.fail("the app failed its self-test (above): nothing was written", "release_selftest")


def release_macos(a, ref, version):
    name = "VCS-Recomp-%s-macos-arm64" % version
    stage = os.path.join(DIST, name)
    if os.path.isdir(stage):
        shutil.rmtree(stage)
    launcher = a.launcher or build_launcher()
    if not os.path.isfile(os.path.join(launcher, "Contents", "MacOS", "VCSLauncher")):
        tc.fail("not an app bundle: " + launcher, "release_failed")
    app = os.path.join(stage, "VCSLauncher.app")
    shutil.copytree(launcher, app, symlinks=True)
    payload = os.path.join(app, "Contents", "Resources", "release")
    shutil.rmtree(payload, ignore_errors=True)  # a launcher that was packaged before
    os.makedirs(payload)
    print("[release] %s: source %s" % (name, "working tree" if a.worktree else ref))
    copy_source(payload, ref, a.worktree)
    with open(os.path.join(payload, "VERSION"), "w", encoding="utf-8") as f:
        f.write(version + "\n")
    print("[release] libraries (deps/)")
    bundle_deps(payload)
    licenses(payload)
    files = sorted(os.path.relpath(os.path.join(d, f), payload).replace(os.sep, "/")
                   for d, _, fs in os.walk(payload) for f in fs)
    commit = "" if a.worktree else git("rev-parse", ref, text=True).strip()
    with open(os.path.join(payload, "RELEASE.json"), "w", encoding="utf-8") as f:
        json.dump({"version": version, "repository": repository(), "commit": commit, "platform": "macos",
                   "files": files + ["RELEASE.json"]}, f, indent=0)
    guard(payload)
    # ad-hoc: no Apple Developer ID yet (players allow the app once in System Settings > Privacy & Security)
    if subprocess.run(["/usr/bin/codesign", "--force", "--deep", "--sign", "-", "--timestamp=none", app]).returncode != 0:
        tc.fail("codesign failed (above)", "release_failed")
    if subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app]).returncode != 0:
        tc.fail("the app's signature doesn't verify (above)", "release_failed")
    self_test_app(app)
    os.makedirs(a.out, exist_ok=True)
    out = os.path.join(a.out, name + ".dmg")
    # the disk image players open: the app next to a link to Applications, to drag it there (tools/dmg.py)
    print("[release] disk image (%d files)" % (len(files) + 1))
    icon = os.path.join(app, "Contents", "Resources", "launcher.icns")
    try:
        dmg.create(stage, out, "VCS Launcher %s" % version, icon if os.path.isfile(icon) else None)
        problems = dmg.check(out, "VCSLauncher.app")
    except (RuntimeError, ValueError, OSError) as e:
        tc.fail("the disk image: %s" % e, "release_failed")
    if problems:
        os.remove(out)
        tc.fail("the disk image: " + "; ".join(problems), "release_failed")
    shutil.rmtree(stage)
    digest = hashlib.sha256(open(out, "rb").read()).hexdigest()
    with open(out + ".sha256", "w", encoding="utf-8") as f:
        f.write("%s  %s\n" % (digest, os.path.basename(out)))
    print("[release] ok: %s (%.0f MB, sha256 %s)" % (out, os.path.getsize(out) / (1 << 20), digest[:16]))
    tc.event(result="ok", path=out, version=version)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    src = ap.add_mutually_exclusive_group()
    src.add_argument("--ref", default=None)
    src.add_argument("--worktree", action="store_true")
    ap.add_argument("--version")
    ap.add_argument("--launcher")
    ap.add_argument("--allow-dirty", action="store_true", help="package --ref even with uncommitted changes")
    ap.add_argument("--out", default=DIST)
    a = ap.parse_args()

    ref = a.ref or "HEAD"
    if not a.worktree and not a.allow_dirty:
        # the launcher is built from the working tree, the source taken from a commit: with uncommitted changes the
        # two don't match (a new launcher next to old scripts - "build tools missing" in the window, 2026-10-30)
        changed = git("status", "--porcelain", "--untracked-files=normal", text=True).splitlines()
        if changed:
            for line in changed[:15]:
                print("[release]   " + line)
            if len(changed) > 15:
                print("[release]   ... and %d more" % (len(changed) - 15))
            tc.fail("uncommitted changes (above): the release would package %s's files next to a launcher built from "
                    "the working tree. Commit them, or use --worktree to package the working tree as it is "
                    "(--allow-dirty to go ahead anyway)" % ref, "release_dirty")
    # VERSION in the repository is the number (the launcher carries it too); a version tag must agree with it, or the
    # release would say one number and its launcher another
    if a.worktree:
        repo_version = tc.source_version()["version"]
    else:
        try:
            repo_version = git("show", ref + ":VERSION", text=True).strip()
        except subprocess.CalledProcessError:
            repo_version = ""
    tag_version = re.sub(r"^v", "", a.ref) if a.ref and re.match(r"v?\d+\.\d+", a.ref) else ""
    if tag_version and repo_version and tag_version != repo_version and not a.version:
        tc.fail("the tag says %s, VERSION says %s: bump VERSION (and commit) before tagging" % (tag_version, repo_version),
                "release_version")
    version = a.version or tag_version or repo_version or "0.0.0-dev"
    release_macos(a, ref, version)


if __name__ == "__main__":
    main()
