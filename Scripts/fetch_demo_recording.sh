#!/bin/bash
# Downloads the demo video's recording into the folder given, each file
# checked against its SHA-256: the light one (Scripts/demo_video.env) or with
# "dark" the dark one (Scripts/demo_video_dark.env); then
#   python3 -I Scripts/make_demo_video.py <folder> <out folder> [--dark]
# makes the website's demo videos and the App Store's app preview from it:
#   Scripts/fetch_demo_recording.sh <folder> [dark]
set -euo pipefail
# A relative folder names a path of the caller's: made absolute before the cd
case "${1:-}" in /*|'') ;; *) set -- "$PWD/$1" "${@:2}" ;; esac
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
DEST="${1:?usage: fetch_demo_recording.sh <folder> [dark]}"
case "${2:-}" in
    "") PINS="$ROOT/Scripts/demo_video.env" ;;
    dark) PINS="$ROOT/Scripts/demo_video_dark.env" ;;
    *) echo "usage: fetch_demo_recording.sh <folder> [dark]" >&2; exit 1 ;;
esac
source "$ROOT/Scripts/fetch_verified.sh"
TAG="$(sed -n 's/^RELEASE_TAG=//p' "$PINS")"
BASE="$RELEASES/$TAG"
mkdir -p "$DEST"
while read -r name sha; do
    case "$name" in ''|'#'*|RELEASE_TAG=*) continue ;; esac
    # Under its own name only once checked
    fetch_pinned "$DEST" "$BASE" "$name" "$sha"
done < "$PINS"
finished=1
