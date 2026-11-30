#!/bin/bash
# Releases a version of the app: sets it everywhere it is written
# (Resources/Info.plist's CFBundleShortVersionString and, one higher, its
# CFBundleVersion; project.yml's MARKETING_VERSION and CURRENT_PROJECT_VERSION;
# CLAUDE.md's "Current version"), builds the website (its pages name the
# version), checks it with Scripts/check_release_version.sh as release.yml
# does, then commits "Version <x.y.z> (<build>)" on main, pushes it and pushes
# the tag v<x.y.z>, which starts release.yml (build, notarization, the DMG).
#   Scripts/release.sh <x.y.z>
#   Scripts/release.sh --bump-only <x.y.z> [<repository folder>]   (the files only: no site, git or tag)
# It stops before changing anything when main has changes, isn't origin/main or
# the tag exists. Stopped after its commit (the push failed): finish by hand with
#   git push origin main && git tag v<x.y.z> && git push origin v<x.y.z>
set -euo pipefail

bump() {
  local version="$1" root="$2"
  local plist="$root/Resources/Info.plist"
  local build=$(( $(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$plist") + 1 ))
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" -c "Set :CFBundleVersion $build" "$plist"
  sed -i '' -E "s/^([[:space:]]+MARKETING_VERSION:[[:space:]]*)\"[^\"]*\"/\\1\"$version\"/; s/^([[:space:]]+CURRENT_PROJECT_VERSION:[[:space:]]*)\"[^\"]*\"/\\1\"$build\"/" "$root/project.yml"
  if [ -f "$root/CLAUDE.md" ]; then
    sed -i '' -E "s/Current version: \\*\\*[0-9.]+\\*\\*/Current version: **$version**/" "$root/CLAUDE.md"
  fi
  "$(dirname "$0")/check_release_version.sh" "v$version" "$root"
}

if [ "${1:-}" = "--bump-only" ]; then
  VERSION="${2:?usage: release.sh --bump-only <x.y.z> [<repository folder>]}"
  bump "$VERSION" "${3:-$(cd "$(dirname "$0")/.." && pwd)}"
  exit 0
fi

VERSION="${1:?usage: release.sh <x.y.z>}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "error: $VERSION isn't x.y.z" >&2; exit 1; }
cd "$(dirname "$0")/.."
ROOT="$(pwd)"

[ "$(git branch --show-current)" = main ] || { echo "error: not on main" >&2; exit 1; }
[ -z "$(git status --porcelain)" ] || { echo "error: the working tree has changes; commit or stash them first" >&2; exit 1; }
git fetch -q origin
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || { echo "error: main isn't origin/main (pull or push first)" >&2; exit 1; }
if git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null || [ -n "$(git ls-remote --tags origin "refs/tags/v$VERSION")" ]; then
  echo "error: the tag v$VERSION exists already" >&2
  exit 1
fi

bump "$VERSION" "$ROOT"
BUILD="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$ROOT/Resources/Info.plist")"
python3 Scripts/build_site.py
python3 Scripts/build_site.py --check

git add -A
git commit -q -m "Version $VERSION ($BUILD)"
git push -q origin main
git tag "v$VERSION"
git push -q origin "v$VERSION"
echo "Version $VERSION ($BUILD) pushed and tagged: release.yml builds it, Finish Mac release attaches the notarized DMG"
