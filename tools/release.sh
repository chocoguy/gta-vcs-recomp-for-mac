#!/bin/sh
# A release from a GitHub tag (docs/LAUNCHER.md "A release"; the user's request, 2026-12-09): checks, the disk image
# signed with the Developer ID and notarized with the frontline-notary profile (tools/release.py), then the tag pushed
# and the GitHub release published with its notes. A thin wrapper: the build, signing and notarizing are release.py's.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
PROFILE="${NOTARY_PROFILE:-frontline-notary}"
DIST="$ROOT/build/dist"

usage() {
    cat >&2 <<'USAGE'
usage: tools/release.sh <version> [--dry-run] [--yes]

  <version>   0.4.0 (VERSION must already say it, committed; the notes are docs/releases/v<version>.md, committed)
  --dry-run   check and build the image signed ad hoc; notarize, tag and publish nothing
  --yes       don't ask before tagging and publishing

Needs: a Developer ID Application certificate in the keychain, the notarytool keychain profile frontline-notary
(NOTARY_PROFILE for another), gh logged in to GitHub (gh auth login).
USAGE
    exit 2
}

version=""
dry=0
yes=0
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) dry=1 ;;
        --yes) yes=1 ;;
        -h|--help) usage ;;
        -*) echo "unknown option $1" >&2; usage ;;
        *) version="$1" ;;
    esac
    shift
done

say() { printf '\n==> %s\n' "$*"; }
fail() { printf 'release: %s\n' "$*" >&2; exit 1; }
# a check a real release stops at; a dry run only reports it
need() {
    if [ "$dry" = 1 ]; then
        echo "   would stop a release: $1"
    else
        fail "$1"
    fi
}

echo "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$' || usage
tag="v$version"
notes="docs/releases/$tag.md"
repo="$(git remote get-url origin | sed -E 's#^(https://github.com/|git@github.com:)##; s#\.git$##')"

say "Checking $tag for $repo"
[ "$(git rev-parse --abbrev-ref HEAD)" = main ] || need "check out main first"
[ -z "$(git status --porcelain --untracked-files=normal)" ] || need "commit or stash your changes first (git status)"
git fetch --quiet origin main --tags || need "cannot fetch from origin"
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main 2>/dev/null || echo none)" ] || need "main differs from origin/main: pull or push first"
! git rev-parse -q --verify "refs/tags/$tag" >/dev/null || fail "$tag already exists here"
[ -z "$(git ls-remote --tags origin "refs/tags/$tag" 2>/dev/null)" ] || fail "$tag already exists on origin"
[ "$(git show HEAD:VERSION 2>/dev/null | tr -d '[:space:]')" = "$version" ] ||
    need "VERSION says $(git show HEAD:VERSION 2>/dev/null | tr -d '[:space:]'), not $version: bump it and commit"
git cat-file -e "HEAD:$notes" 2>/dev/null || need "no release notes committed at $notes (AGENTS.md \"Release notes\")"
[ ! -f "$notes" ] || [ -s "$notes" ] || need "$notes is empty"
security find-identity -v -p codesigning | grep -q '"Developer ID Application: ' ||
    need "no Developer ID Application certificate in the keychain"
if [ "$dry" = 0 ]; then
    xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1 ||
        fail "the notarytool profile $PROFILE doesn't work (xcrun notarytool store-credentials $PROFILE ...)"
    command -v gh >/dev/null && gh auth status >/dev/null 2>&1 || fail "install gh and run gh auth login"
fi
echo "   $tag from $(git rev-parse --short HEAD)"

say "Building the disk image"
if [ "$dry" = 1 ]; then
    python3 -I tools/release.py --worktree --version "$version"
else
    python3 -I tools/release.py --ref HEAD --identity auto --notary-profile "$PROFILE"
fi
image="$DIST/VCS-Recomp-$version-macos-arm64.dmg"
[ -f "$image" ] && [ -f "$image.sha256" ] || fail "release.py made no $image"

say "Publishing"
if [ "$dry" = 1 ]; then
    echo "   (dry run) git tag -a $tag -m 'VCS Recomp $version' && git push origin $tag"
    echo "   (dry run) gh release create $tag $(basename "$image") $(basename "$image").sha256 --title 'GTA Vice City Stories Launcher $tag' --notes-file $notes"
    echo "Dry run done: $image (signed ad hoc, not notarized)."
    exit 0
fi
if [ "$yes" = 0 ]; then
    printf 'Tag %s, push it and publish the release on GitHub? [y/N] ' "$tag"
    read -r answer
    case "$answer" in
        y|Y|yes) ;;
        *) echo "Stopped before tagging. The notarized image is $image."; exit 1 ;;
    esac
fi
git tag -a "$tag" -m "VCS Recomp $version"
git push origin "$tag"
gh release create "$tag" "$image" "$image.sha256" --repo "$repo" --verify-tag \
    --title "GTA Vice City Stories Launcher $tag" --notes-file "$notes"
echo "Published $tag: https://github.com/$repo/releases/tag/$tag"
