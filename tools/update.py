#!/usr/bin/env python3
"""Update the launcher to the newest release on GitHub. Only when asked; nothing is sent but the request itself.

    python3 tools/update.py check                  the newest release vs this one (RELEASE.json's version)
    python3 tools/update.py apply [--zip FILE]     the newest release's VCSLauncher.app in place of the running one
                                                   ($VCS_APP_BUNDLE, set by the launcher); FILE: its .dmg (or a zip)
    python3 tools/update.py install --from DIR --to FOLDER   VCSLauncher.app's release files into the folder the game
                                                   is built in (the launcher runs it at start when they differ)

Releases are a disk image (.dmg, tools/dmg.py) holding VCSLauncher.app, whose Contents/Resources/release has the
release's files; the game is built in ~/Library/Application Support/VCSRecomp/install (VCS_INSTALL_DIR), filled with
`install` - only files whose bytes changed are written, so a rebuild after an update stays incremental; build/,
generated/ and anything added stay. `apply` mounts the image out of Finder's sight, copies the app out with ditto (its
signature and modes stay) and replaces the app bundle where it is (the old one moved aside first, then removed); the
next start puts the new files in place. An app macOS runs from a quarantined download in place (App Translocation, a
read-only copy) can't be replaced: it has to be moved to Applications first. A git clone isn't a release: update it
with git pull.
"""
import argparse
import filecmp
import hashlib
import json
import os
import re
import shutil
import sys
import urllib.error
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import dmg  # noqa: E402
import toolchain as tc  # noqa: E402

RELEASE_JSON = os.path.join(tc.ROOT, "RELEASE.json")
UPDATE_DIR = os.path.join(tc.BUILD, "update")
KEEP = ("build/", "generated/")  # never replaced or removed
ASSET_SUFFIX = "-macos-arm64.dmg"


def this_release():
    try:
        with open(RELEASE_JSON, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def version_key(v):
    return [int(x) for x in re.findall(r"\d+", v)] or [0]


def latest(repo):
    req = urllib.request.Request("https://api.github.com/repos/%s/releases/latest" % repo,
                                 headers={"Accept": "application/vnd.github+json", "User-Agent": "vcs-recomp-update"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            data = json.load(r)
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return None  # no release published yet
        tc.fail("GitHub answered %d" % e.code, "network")
    except (OSError, ValueError) as e:
        tc.fail("could not reach GitHub: %s" % e, "network")
    assets = {a["name"]: a["browser_download_url"] for a in data.get("assets", [])}
    # the disk image
    zips = [n for n in assets if n.endswith(ASSET_SUFFIX)]
    return {"version": re.sub(r"^v", "", data.get("tag_name", "")), "url": data.get("html_url", ""),
            "zip": assets[zips[0]] if zips else "", "sha256": assets.get(zips[0] + ".sha256", "") if zips else ""}


def check():
    mine = this_release()
    if not mine:
        message = ("This is a git clone, not a release: update it with git pull, then build again."
                   if os.path.exists(os.path.join(tc.ROOT, ".git")) else "No RELEASE.json: not a release folder.")
        print("[update] " + message)
        tc.event(result="ok", newer=False, message=message)
        return
    repo = mine.get("repository") or ""
    if not repo:
        tc.fail("RELEASE.json names no repository", "error")
    found = latest(repo)
    if not found or not found["version"]:
        message = "No release published yet on github.com/%s." % repo
        print("[update] " + message)
        tc.event(result="ok", newer=False, message=message)
        return
    newer = version_key(found["version"]) > version_key(mine["version"])
    print("[update] this: %s, newest: %s%s" % (mine["version"], found["version"], " - an update is available" if newer else ""))
    tc.event(result="ok", newer=newer, current=mine["version"], latest=found["version"], url=found["url"],
             zip=found["zip"], message="" if newer else "You have the latest release (%s)." % mine["version"])


def download(url, out):
    tc.stage("download", "Downloading the new release")
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with urllib.request.urlopen(url, timeout=60) as r, open(out + ".part", "wb") as f:
        total = int(r.headers.get("Content-Length") or 0)
        done = 0
        while True:
            chunk = r.read(1 << 20)
            if not chunk:
                break
            f.write(chunk)
            done += len(chunk)
            tc.event(progress=done >> 20, total=total >> 20, eta=None, note="MB")
    os.replace(out + ".part", out)


def verified_download(found, out):
    download(found["zip"], out)
    if found["sha256"]:
        with urllib.request.urlopen(found["sha256"], timeout=30) as r:
            want = r.read().decode().split()[0].lower()
        got = hashlib.sha256(open(out, "rb").read()).hexdigest()
        if got != want:
            os.remove(out)
            tc.fail("the download's checksum doesn't match: try again", "network")


def apply_app(mine, zip_path=None):
    """macOS: the new release's VCSLauncher.app in place of the running one ($VCS_APP_BUNDLE). Its files go into the
    install folder when the launcher next starts (install below)."""
    import subprocess
    bundle = os.environ.get("VCS_APP_BUNDLE", "")
    if not bundle or not os.path.isdir(os.path.join(bundle, "Contents")):
        tc.fail("not started from VCSLauncher.app ($VCS_APP_BUNDLE isn't set): a git clone updates with git pull",
                "git_checkout")
    if "/AppTranslocation/" in bundle:
        tc.fail("macOS runs the launcher from a read-only copy of the download: move VCSLauncher.app to Applications "
                "(drag it there in Finder), start it from there, then update again", "app_translocated")
    version = None
    if not zip_path:
        found = latest(mine.get("repository", ""))
        if not found or not found["zip"]:
            tc.fail("no macOS release found on GitHub", "network")
        if version_key(found["version"]) <= version_key(mine["version"]):
            print("[update] already the newest (%s)" % mine["version"])
            tc.event(result="ok", version=mine["version"])
            return
        zip_path = os.path.join(UPDATE_DIR, found["zip"].rsplit("/", 1)[1])
        verified_download(found, zip_path)
        version = found["version"]
    tc.stage("apply", "Putting the new release in place")
    unpacked = os.path.join(UPDATE_DIR, "app")
    shutil.rmtree(unpacked, ignore_errors=True)
    os.makedirs(unpacked)
    with open(zip_path, "rb") as f:
        is_zip = f.read(4) == b"PK\x03\x04"
    if is_zip:  # a zip of the app given by hand (--zip): releases are disk images, a zip still works
        if subprocess.run(["/usr/bin/ditto", "-x", "-k", zip_path, unpacked]).returncode != 0:
            tc.fail("could not unzip " + zip_path, "error")
    else:  # the release's disk image: mounted out of sight, the app copied out with ditto (modes, signature)
        try:
            with dmg.attached(zip_path) as mount:
                app = dmg.find_app(mount)
                if not app or subprocess.run(["/usr/bin/ditto", app,
                                              os.path.join(unpacked, "VCSLauncher.app")]).returncode != 0:
                    tc.fail("no VCSLauncher.app could be copied from " + zip_path, "error")
        except RuntimeError as e:
            tc.fail("could not open the disk image %s: %s" % (zip_path, e), "error")
    new = dmg.find_app(unpacked)
    release = os.path.join(new, "Contents", "Resources", "release", "RELEASE.json")
    if not os.path.isfile(release):
        tc.fail("not a macOS release (no VCSLauncher.app with its files): " + zip_path, "error")
    with open(release, encoding="utf-8") as f:
        version = version or json.load(f).get("version", "?")
    old = bundle.rstrip("/") + ".old"
    shutil.rmtree(old, ignore_errors=True)
    try:
        os.rename(bundle, old)  # the running launcher keeps its open files
        shutil.move(new, bundle)
    except OSError as e:
        if os.path.isdir(old) and not os.path.isdir(bundle):
            os.rename(old, bundle)
        tc.fail("could not replace %s (%s): move it to a folder you can write to (Applications), or download the new "
                "release yourself" % (bundle, e), "update_incomplete")
    shutil.rmtree(old, ignore_errors=True)
    shutil.rmtree(unpacked, ignore_errors=True)
    print("[update] %s -> %s: %s. Start the launcher again; it puts the new files in place, then build the game again."
          % (mine["version"], version, bundle))
    tc.event(result="ok", version=version, restart=True)


def install(source, target):
    """VCSLauncher.app's release files (source: its Contents/Resources/release) into the install folder: the files whose
    bytes differ written, the ones the previous release had and this one doesn't removed (RELEASE.json lists them),
    build/ and generated/ left alone. RELEASE.json last, so an interrupted install is redone."""
    new = None
    try:
        with open(os.path.join(source, "RELEASE.json"), encoding="utf-8") as f:
            new = json.load(f)
    except (OSError, ValueError):
        tc.fail("not a release's files (no RELEASE.json): " + source, "install_failed")
    try:
        with open(os.path.join(target, "RELEASE.json"), encoding="utf-8") as f:
            old = json.load(f)
    except (OSError, ValueError):
        old = {}
    tc.stage("install", "Putting the game's files in place" if not old else
             "Putting version %s's files in place" % new.get("version", "?"))
    names = [n for n in new.get("files", []) if n != "RELEASE.json" and not n.startswith(KEEP)]
    written = 0
    for i, rel in enumerate(names):
        src = os.path.join(source, *rel.split("/"))
        dst = os.path.join(target, *rel.split("/"))
        if not os.path.abspath(dst).startswith(os.path.abspath(target) + os.sep) or not os.path.isfile(src):
            continue
        if os.path.isfile(dst) and os.path.getsize(dst) == os.path.getsize(src) and filecmp.cmp(src, dst, shallow=False):
            continue  # the same bytes: its date stays, and nothing rebuilds for it
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        tmp = dst + ".new"
        shutil.copyfile(src, tmp)
        shutil.copymode(src, tmp)  # the scripts' executable bits
        os.replace(tmp, dst)
        written += 1
        if i % 200 == 0:
            tc.event(progress=i, total=len(names), eta=None, note="files")
    gone = sorted(set(old.get("files", [])) - set(new.get("files", [])))
    removed = 0
    for rel in gone:
        if rel.startswith(KEEP):
            continue
        path = os.path.join(target, *rel.split("/"))
        if os.path.isfile(path):
            os.remove(path)
            removed += 1
    shutil.copyfile(os.path.join(source, "RELEASE.json"), os.path.join(target, "RELEASE.json"))
    print("[update] %s: %d files written, %d already current, %d removed (%s)"
          % (new.get("version", "?"), written, len(names) - written, removed, target))
    tc.event(result="ok", version=new.get("version", ""), written=written, removed=removed)


def apply(zip_path=None):
    mine = this_release()
    if not mine:
        tc.fail("not a release folder (no RELEASE.json): a git clone updates with git pull", "git_checkout")
    apply_app(mine, zip_path)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("check")
    p = sub.add_parser("apply")
    p.add_argument("--zip", help="a release's .dmg (or a zip of the app) to apply instead of downloading the newest")
    p = sub.add_parser("install")
    p.add_argument("--from", dest="source", required=True, help="the release's files (VCSLauncher.app's)")
    p.add_argument("--to", dest="target", required=True, help="the install folder")
    a = ap.parse_args()
    if a.cmd == "install":
        install(a.source, a.target)
        return
    if a.cmd == "check":
        check()
    else:
        apply(a.zip)


if __name__ == "__main__":
    main()
