#!/bin/bash
# Downloads the screenshots' originals (Scripts/screenshots.env: a zip of PNGs per
# language in a pre-release, Scripts/make_site_images.py publish makes it), each
# zip checked against its SHA-256, and unpacks them into <folder>/<lang>/
# (build/screenshots unless given):
#   Scripts/fetch_screenshots.sh [<folder>]
set -euo pipefail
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
    fetch_verified "$name" "$BASE/$name" "$sha" "$DEST/$name"
    rm -rf "${DEST:?}/$lang"
    mkdir -p "$DEST/$lang"
    unzip -q -o "$DEST/$name" -d "$DEST/$lang"
    rm "$DEST/$name"
done < "$ROOT/Scripts/screenshots.env"
