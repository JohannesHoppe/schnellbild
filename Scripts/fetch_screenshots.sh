#!/bin/bash
# Downloads the screenshots' originals (Scripts/screenshots.env: a zip of PNGs per
# language in a pre-release, Scripts/make_site_images.py publish makes it), each
# zip checked against its SHA-256, and unpacks them into <folder>/<lang>/
# (build/screenshots unless given):
#   Scripts/fetch_screenshots.sh [<folder>]
set -euo pipefail
# A relative argument names a path of the caller's: made absolute before the cd
for arg in "$@"; do shift; case "$arg" in /*|'') set -- "$@" "$arg" ;; *) set -- "$@" "$PWD/$arg" ;; esac; done
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
DEST="${1:-$ROOT/build/screenshots}"
source "$ROOT/Scripts/fetch_verified.sh"
TAG="$(sed -n 's/^RELEASE_TAG=//p' "$ROOT/Scripts/screenshots.env")"
BASE="$RELEASES/$TAG"
mkdir -p "$DEST"
while read -r name sha; do
    case "$name" in ''|'#'*|RELEASE_TAG=*) continue ;; esac
    lang="${name#screenshots-}"; lang="${lang%.zip}"
    # Under its own name only once checked
    fetch_pinned "$DEST" "$BASE" "$name" "$sha"
    rm -rf "${DEST:?}/$lang"
    mkdir -p "$DEST/$lang"
    unzip -q -o "$DEST/$name" -d "$DEST/$lang"
    rm "$DEST/$name"
done < "$ROOT/Scripts/screenshots.env"
