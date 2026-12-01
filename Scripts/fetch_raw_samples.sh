#!/bin/bash
# Downloads the camera RAW samples PictureDecoderTests decodes
# (Scripts/raw_samples.env: raw.pixls.us files under CC0 1.0, kept unchanged
# as a pre-release of this repository) into the folder given (default
# Vendor/RawSamples), each file checked against its SHA-256; a file there
# already is kept while its SHA-256 matches. In Vendor/RawSamples everything
# else (a sample not pinned, .DS_Store, a .part left over) is removed,
# since FormatVisualTests takes every file there for a sample. Test data
# only, never in the app.
#   Scripts/fetch_raw_samples.sh [<folder>]
set -euo pipefail
# A relative argument names a path of the caller's: made absolute before the cd
for arg in "$@"; do shift; case "$arg" in /*|'') set -- "$@" "$arg" ;; *) set -- "$@" "$PWD/$arg" ;; esac; done
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
DEST="${1:-$ROOT/Vendor/RawSamples}"
source "$ROOT/Scripts/fetch_verified.sh"
TAG="$(sed -n 's/^RELEASE_TAG=//p' "$ROOT/Scripts/raw_samples.env")"
mkdir -p "$DEST"
pinned=()
while read -r name sha; do
    case "$name" in ''|'#'*|RELEASE_TAG=*) continue ;; esac
    fetch_pinned "$DEST" "$RELEASES/$TAG" "$name" "$sha"
    pinned+=("$name")
done < "$ROOT/Scripts/raw_samples.env"
# Only the folder of our own: another folder given keeps what else is in it
if [ "$DEST" = "$ROOT/Vendor/RawSamples" ]; then
    prune_except "$DEST" raw_samples.env "${pinned[@]}"
fi
