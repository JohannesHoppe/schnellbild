#!/bin/bash
# Builds Schnellbild.app from the checked-out commit in a fixed folder, so that
# the same commit and the same Xcode give the same bytes on every Mac. The
# release (release.yml) is built this way; Scripts/compare_apps.py compares two
# builds, or a build with a downloaded app.
#
# Why the folder is fixed: where Swift checks that a closure doesn't escape, it
# compiles the length of the source file's absolute path into the binary.
#
# Only what is committed is built. Vendor/ (each file checked against its
# pinned SHA-256) is taken along, the app ends in build/Schnellbild.app.
#
#   Scripts/reproducible_build.sh
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
WORK=/private/tmp/schnellbild-build

"$ROOT/Scripts/fetch_vlckit.sh"
[ -z "$(git status --porcelain)" ] || echo "   (uncommitted changes are left out: $(git rev-parse HEAD) is built)"

rm -rf "$WORK"
# Without -p: a folder someone else keeps there stops the build
mkdir "$WORK"
trap 'rm -rf "$WORK"' EXIT
git archive HEAD | tar -x -C "$WORK"
# Clones where the file system can
cp -cR "$ROOT/Vendor" "$WORK/Vendor" 2>/dev/null || { rm -rf "$WORK/Vendor"; ditto "$ROOT/Vendor" "$WORK/Vendor"; }
"$WORK/Scripts/build_app.sh"
mkdir -p "$ROOT/build"
rm -rf "$ROOT/build/Schnellbild.app"
ditto "$WORK/build/Schnellbild.app" "$ROOT/build/Schnellbild.app"
echo "==> $ROOT/build/Schnellbild.app, from $(git rev-parse HEAD)"
