#!/bin/bash
# Builds the comparison tool and makes one comparison sheet per photo.
#   Experiments/Upscale/run.sh <work folder> <RealESRGAN .mlpackage> <photo>...
# Each photo (2048 px wide works best) is reduced to 512 px with Lanczos, then
# upscaled 4x by each method; the photo itself is the reference in the sheet.
# Everything lands in the work folder: inputs/, out/, sheets/, times.txt.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="${1:?usage: run.sh <work folder> <model.mlpackage> <photo>...}"
MODEL="${2:?usage: run.sh <work folder> <model.mlpackage> <photo>...}"
shift 2
mkdir -p "$WORK/inputs" "$WORK/out" "$WORK/sheets" "$WORK/ref"
TOOL="$WORK/upscale"
swiftc -O "$HERE/Upscale.swift" -o "$TOOL"

for photo in "$@"; do
    name="$(basename "${photo%.*}")"
    cp "$photo" "$WORK/ref/$name.jpg"
    "$TOOL" prepare "$photo" "$WORK/inputs/$name.png" 512
done

: > "$WORK/times.txt"
for method in lanczos apple esrgan; do
    # /usr/bin/time -l reports the process's peak memory footprint per method.
    ESRGAN_MODEL="$MODEL" /usr/bin/time -l "$TOOL" run "$method" "$WORK/out" "$WORK"/inputs/*.png 2>&1 \
        | grep -E "^($method|esrgan|apple)|peak memory|real" | tee -a "$WORK/times.txt"
done

for input in "$WORK"/inputs/*.png; do
    name="$(basename "${input%.png}")"
    note() { grep -E "^$1 $name " "$WORK/times.txt" | sed -E 's/.*: ([0-9]+ ms).*/\1/'; }
    notes="Time for this picture on this Mac: Lanczos $(note lanczos), Apple $(note apple), Real-ESRGAN $(note esrgan) (first picture of a run includes warm-up). Yellow square: the 100 % crops below."
    "$TOOL" sheet "$name" "$WORK/ref/$name.jpg" "$WORK/out/$name.lanczos.png" "$WORK/out/$name.apple.png" \
        "$WORK/out/$name.esrgan.png" "$WORK/sheets/$name.jpg" "$notes"
    echo "$WORK/sheets/$name.jpg"
done
