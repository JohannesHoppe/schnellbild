#!/bin/bash
# Compares two VLCKit builds byte for byte (vlckit-lgpl.yml with `twice`).
#
#   Scripts/compare_vlckit_builds.sh <build A> <build B>
#
# Each folder holds what one build left: VLCKit-lgpl.xcframework.zip and
# manifest.txt (Scripts/vlckit_manifest.py). Prints the zip's and the unpacked
# framework's SHA-256 (tree_sha256, what fetch_vlckit.sh pins) of each, every
# line of the manifests that differs (the framework's files, the files
# published with it, each static library and each object file in them), and
# for each file of the framework that differs where it differs: the sections'
# sizes, the load commands and the strings in one and not the other. Exits
# with 1 when anything differs.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/Scripts/fetch_verified.sh"
A="$(cd "${1:?usage: compare_vlckit_builds.sh <build A> <build B>}" && pwd)"
B="$(cd "${2:?usage: compare_vlckit_builds.sh <build A> <build B>}" && pwd)"
TMP="$(mktemp -d)"
# bash 3.2 reports an aborted expansion (an unset variable) as success once an
# EXIT trap runs: the trap fails unless the script got to its end.
trap 'rm -rf "$TMP"; [ -n "${finished:-}" ] || exit 1' EXIT

same=1
for side in A B; do
    dir="${!side}"
    mkdir -p "$TMP/$side"
    ditto -x -k "$dir/VLCKit-lgpl.xcframework.zip" "$TMP/$side"
    echo "$side: zip $(sha256_of "$dir/VLCKit-lgpl.xcframework.zip"), tree $(tree_sha256 "$TMP/$side/VLCKit.xcframework")"
done
cmp -s "$A/VLCKit-lgpl.xcframework.zip" "$B/VLCKit-lgpl.xcframework.zip" || { echo "==> The zips differ"; same=0; }

echo "==> Lines of the manifests that differ (< A, > B)"
if diff "$A/manifest.txt" "$B/manifest.txt" > "$TMP/manifest.diff"; then
    echo "none"
else
    same=0
    grep -c '^[<>]' "$TMP/manifest.diff" | sed 's/^/lines: /'
    for kind in framework dist library object; do
        echo "-- $kind: $(grep -c "^< [0-9a-f]*  $kind " "$TMP/manifest.diff" || true) differ"
    done
    head -400 "$TMP/manifest.diff"
fi

# Where a file of the framework differs
(cd "$TMP/A" && find VLCKit.xcframework -type f | LC_ALL=C sort) > "$TMP/files"
while IFS= read -r file; do
    if [ ! -f "$TMP/B/$file" ]; then echo "==> only in A: $file"; same=0; continue; fi
    cmp -s "$TMP/A/$file" "$TMP/B/$file" && continue
    same=0
    echo "==> $file differs: $(cmp -l "$TMP/A/$file" "$TMP/B/$file" | wc -l | tr -d ' ') bytes, first at byte $(cmp "$TMP/A/$file" "$TMP/B/$file" | sed -E 's/.*(char|byte) ([0-9]+).*/\2/')"
    if file "$TMP/A/$file" | grep -q Mach-O; then
        echo "-- sections"
        diff <(size -m "$TMP/A/$file" | sed "s#$TMP/A/##") <(size -m "$TMP/B/$file" | sed "s#$TMP/B/##") || true
        echo "-- load commands"
        diff <(otool -l "$TMP/A/$file" | sed "s#$TMP/A/##") <(otool -l "$TMP/B/$file" | sed "s#$TMP/B/##") | head -60 || true
    fi
    echo "-- strings in one and not the other"
    diff <(strings -a "$TMP/A/$file" | LC_ALL=C sort -u) <(strings -a "$TMP/B/$file" | LC_ALL=C sort -u) | grep '^[<>]' | head -80 || true
done < "$TMP/files"
(cd "$TMP/B" && find VLCKit.xcframework -type f | LC_ALL=C sort) | comm -13 "$TMP/files" - | sed 's/^/==> only in B: /' | grep . && same=0

if [ "$same" = 1 ]; then
    echo "==> Byte for byte the same"
else
    echo "==> The builds differ" >&2
fi
finished=1
[ "$same" = 1 ]
