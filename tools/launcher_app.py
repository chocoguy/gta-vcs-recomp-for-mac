#!/usr/bin/env python3
"""VCSLauncher.app: the SwiftUI launcher (launcher/Sources/*.swift) built with the Command Line Tools' swiftc and put
together here - Info.plist, the icon (launcher/AppIcon.png -> launcher.icns), an ad-hoc signature. No Xcode, no
CMake (docs/LAUNCHER.md; DECISIONS.md 2026-12-09). Standard library only.

    python3 tools/launcher_app.py [--out DIR] [--debug]     VCSLauncher.app in DIR (the repository's root)
tools/build.py --launcher runs it.
"""
import argparse
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import toolchain as tc  # noqa: E402

SOURCES = os.path.join(tc.ROOT, "launcher", "Sources")
ICON = os.path.join(tc.ROOT, "launcher", "AppIcon.png")
BUNDLE_ID = "io.github.chocoguy.vcs-launcher"
NAME = "VCSLauncher"


def version():
    with open(os.path.join(tc.ROOT, "VERSION"), encoding="utf-8") as f:
        return f.read().strip()


def build_number(v):
    parts = (v.split("-")[0].split(".") + ["0", "0", "0"])[:3]
    a, b, c = (int(p) if p.isdigit() else 0 for p in parts)
    return str(a * 10000 + b * 100 + c)


def info_plist(v):
    return {
        "CFBundleDevelopmentRegion": "en",
        "CFBundleExecutable": NAME,
        "CFBundleIconFile": "launcher",
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "VCS Launcher",
        "CFBundleDisplayName": "VCS Launcher",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": v.split("-")[0],
        "CFBundleVersion": build_number(v),
        "LSMinimumSystemVersion": tc.MACOS_DEPLOYMENT_TARGET,
        "LSApplicationCategoryType": "public.app-category.games",
        "NSHighResolutionCapable": True,
        "NSPrincipalClass": "NSApplication",
        "NSSupportsAutomaticTermination": False,
        "VCSVersion": v,
        "NSRemovableVolumesUsageDescription": "VCS Launcher reads your disc image if you keep it on an external drive.",
        "NSNetworkVolumesUsageDescription": "VCS Launcher reads your disc image if you keep it on a network drive.",
    }


def make_icns(png, out):
    """launcher.icns from the 1024 px PNG (sips scales each size, iconutil packs them)"""
    work = tempfile.mkdtemp(prefix="vcs_icon_")
    try:
        iconset = os.path.join(work, "launcher.iconset")
        os.makedirs(iconset)
        for size in (16, 32, 128, 256, 512):
            for scale, suffix in ((1, ""), (2, "@2x")):
                px = size * scale
                subprocess.check_call(["/usr/bin/sips", "-z", str(px), str(px), png, "--out",
                                       os.path.join(iconset, "icon_%dx%d%s.png" % (size, size, suffix))],
                                      stdout=subprocess.DEVNULL)
        subprocess.check_call(["/usr/bin/iconutil", "-c", "icns", iconset, "-o", out])
    finally:
        shutil.rmtree(work, ignore_errors=True)


def build(out_dir=None, debug=False):
    out_dir = out_dir or tc.ROOT
    app = os.path.join(out_dir, NAME + ".app")
    work = os.path.join(tc.BUILD, "launcher")
    os.makedirs(work, exist_ok=True)
    sources = sorted(os.path.join(SOURCES, n) for n in os.listdir(SOURCES) if n.endswith(".swift"))
    exe = os.path.join(work, NAME)
    tc.stage("launcher", "Building the launcher")
    # the Command Line Tools' swiftc through xcrun (Xcode's when it is the selected developer folder: the same
    # compiler); Swift 5 mode, whole module, macOS 26
    cmd = ["xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
           "-target", "arm64-apple-macos" + tc.MACOS_DEPLOYMENT_TARGET,
           "-Onone" if debug else "-O", "-whole-module-optimization", "-module-name", NAME,
           "-o", exe] + sources
    log = os.path.join(tc.BUILD, "build_launcher.log")
    print("[launcher] swiftc %d files" % len(sources))
    with open(log, "w", encoding="utf-8") as f:
        f.write(" ".join(cmd) + "\n")
        f.flush()
        code = subprocess.call(cmd, stdout=f, stderr=subprocess.STDOUT)
    if code != 0:
        print(tc.tail(log, 40))
        tc.fail("the launcher didn't compile (build/build_launcher.log)", "build_failed", log)

    v = version()
    contents = os.path.join(app, "Contents")
    for d in ("MacOS", "Resources"):
        os.makedirs(os.path.join(contents, d), exist_ok=True)
    shutil.copy2(exe, os.path.join(contents, "MacOS", NAME))
    with open(os.path.join(contents, "Info.plist"), "wb") as f:
        plistlib.dump(info_plist(v), f)
    with open(os.path.join(contents, "PkgInfo"), "w", encoding="ascii") as f:
        f.write("APPL????")
    icns = os.path.join(contents, "Resources", "launcher.icns")
    if os.path.isfile(ICON) and (not os.path.isfile(icns) or os.path.getmtime(ICON) > os.path.getmtime(icns)):
        make_icns(ICON, icns)
    # the C++ launcher's leftovers in an app built before 2026-12-09
    for stale in ("launcher.png",):
        p = os.path.join(contents, "Resources", stale)
        if os.path.isfile(p):
            os.remove(p)
    # ad-hoc (no Apple Developer ID; tools/release.py signs the release's copy again with its files inside)
    if subprocess.call(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", app]) != 0:
        tc.fail("codesign failed (above)", "build_failed")
    print("[launcher] ok: %s (version %s)" % (os.path.relpath(app, tc.ROOT) if app.startswith(tc.ROOT) else app, v))
    tc.event(result="ok", exe=os.path.basename(app))
    return app


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out")
    ap.add_argument("--debug", action="store_true")
    a = ap.parse_args()
    build(a.out, a.debug)


if __name__ == "__main__":
    main()
