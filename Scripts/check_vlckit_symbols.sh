#!/bin/bash
# VLCKit exports the libraries VLC carries (libarchive, zlib, FFmpeg …) along
# with its own API, and the linker binds a name to the first library that has
# it. Only VLC's own names may come from VLCKit; anything else would run in
# VLC's copy of a library instead of the system's. Fails on such a name, and
# when nm can't read one of the app's programs.
#
#   Scripts/check_vlckit_symbols.sh <Schnellbild.app>
set -euo pipefail
APP="${1:?usage: check_vlckit_symbols.sh <Schnellbild.app>}"

symbols="" programs=0
while IFS= read -r -d '' program; do
  # An assignment of its own: a failing nm ends the script
  listed="$(nm -m "$program")"
  symbols+="$listed"$'\n'
  programs=$((programs + 1))
done < <(find "$APP/Contents" -path '*/Contents/MacOS/*' -type f -print0)
[ "$programs" -gt 0 ] || { echo "error: no program in $APP" >&2; exit 1; }

foreign="$(awk '/\(from VLCKit\)/ && $3 !~ /^_(libvlc_|VLC|kVLC|OBJC_(CLASS|METACLASS)_\$_VLC)/ { print $3 }' <<< "$symbols" | sort -u)"
if [ -n "$foreign" ]; then
  echo "error: taken from VLCKit, not from the library meant:" >&2
  echo "$foreign" >&2
  exit 1
fi
