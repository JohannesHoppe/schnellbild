#!/bin/bash
# Releases a version of the app: sets it everywhere it is written
# (Resources/Info.plist's CFBundleShortVersionString and, one higher, its
# CFBundleVersion; project.yml's MARKETING_VERSION and CURRENT_PROJECT_VERSION;
# CLAUDE.md's "Current version"), builds the website (its pages name the
# version), checks it with Scripts/check_release_version.sh as release.yml
# does, then commits "Version <x.y.z> (<build>)" on main, tags it v<x.y.z>,
# pushes main and pushes the tag. The tag starts release.yml, which waits for
# CI's run of that commit and builds only once it is green (build,
# notarization, the DMG).
#   Scripts/release.sh <x.y.z>
#   Scripts/release.sh --bump-only <x.y.z> [<repository folder>]   (the files only: no site, git or tag)
# The version is x.y.z and higher than the app's. It stops before changing
# anything when main has changes, isn't origin/main, the tag exists or the
# website's check fails; a failure after the files are rewritten and before
# the commit puts them back. Stopped at a push (the commit and the tag are
# made): finish by hand with
#   git push origin main && git push origin v<x.y.z>
set -euo pipefail

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"

# Whether version $1 is higher than version $2 (both x.y.z)
higher() {
  local a b i
  IFS=. read -r -a a <<< "$1"
  IFS=. read -r -a b <<< "$2"
  for i in 0 1 2; do
    if (( 10#${a[i]:-0} > 10#${b[i]:-0} )); then return 0; fi
    if (( 10#${a[i]:-0} < 10#${b[i]:-0} )); then return 1; fi
  done
  return 1
}

bump() {
  local version="$1" root="$2"
  local plist="$root/Resources/Info.plist"
  local current previous build
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "error: $version isn't x.y.z" >&2; exit 1; }
  current="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$plist")"
  higher "$version" "$current" || { echo "error: $version isn't higher than the app's version $current" >&2; exit 1; }
  previous="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$plist")"
  [[ "$previous" =~ ^[0-9]+$ ]] || { echo "error: the build number (CFBundleVersion) '$previous' isn't a number" >&2; exit 1; }
  build=$(( previous + 1 ))
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" -c "Set :CFBundleVersion $build" "$plist"
  sed -i '' -E "s/^([[:space:]]+MARKETING_VERSION:[[:space:]]*)\"[^\"]*\"/\\1\"$version\"/; s/^([[:space:]]+CURRENT_PROJECT_VERSION:[[:space:]]*)\"[^\"]*\"/\\1\"$build\"/" "$root/project.yml"
  if [ -f "$root/CLAUDE.md" ]; then
    sed -i '' -E "s/Current version: \\*\\*[0-9.]+\\*\\*/Current version: **$version**/" "$root/CLAUDE.md"
  fi
  "$SCRIPTS/check_release_version.sh" "v$version" "$root"
}

if [ "${1:-}" = "--bump-only" ]; then
  VERSION="${2:?usage: release.sh --bump-only <x.y.z> [<repository folder>]}"
  bump "$VERSION" "${3:-$(cd "$SCRIPTS/.." && pwd)}"
  exit 0
fi

VERSION="${1:?usage: release.sh <x.y.z>}"
cd "$SCRIPTS/.."
ROOT="$(pwd)"

[ "$(git branch --show-current)" = main ] || { echo "error: not on main" >&2; exit 1; }
[ -z "$(git status --porcelain)" ] || { echo "error: the working tree has changes; commit or stash them first" >&2; exit 1; }
git fetch -q origin
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || { echo "error: main isn't origin/main (pull or push first)" >&2; exit 1; }
# An assignment, so a failed lookup stops the script instead of reading as "no such tag"
remote_tag="$(git ls-remote --tags origin "refs/tags/v$VERSION")"
if git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null || [ -n "$remote_tag" ]; then
  echo "error: the tag v$VERSION exists already" >&2
  exit 1
fi
# The website builds without a problem before any file changes
python3 Scripts/build_site.py --check

# Puts the files back when the run stops between rewriting them and the commit
restore() {
  [ -n "${finished:-}" ] && return 0
  if [ -n "${rewritten:-}" ]; then
    git checkout -q -- .
    git clean -fdq -- docs
    echo "error: stopped before the commit; the files are as they were" >&2
  fi
  exit 1
}
trap restore EXIT

rewritten=1
bump "$VERSION" "$ROOT"
BUILD="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$ROOT/Resources/Info.plist")"
python3 Scripts/build_site.py
python3 Scripts/build_site.py --check

git add -A
git commit -q -m "Version $VERSION ($BUILD)"
git tag "v$VERSION"
rewritten=
git push -q origin main
git push -q origin "v$VERSION"
echo "Version $VERSION ($BUILD) pushed and tagged: release.yml builds it once CI is green, Finish Mac release attaches the notarized DMG"
finished=1
