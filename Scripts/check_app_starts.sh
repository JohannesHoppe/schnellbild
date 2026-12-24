#!/bin/bash
# Starts Schnellbild.app and ends it again: macOS lets it run with its
# signature, and it finds every library it links. Fails when it ends by itself
# within START_SECONDS (default 10). Only the program is started, not through
# LaunchServices, so nothing is registered and nothing else needs closing.
#
#   Scripts/check_app_starts.sh <Schnellbild.app>
set -euo pipefail
APP="${1:?usage: check_app_starts.sh <Schnellbild.app>}"

"$APP/Contents/MacOS/Schnellbild" &
pid=$!
for _ in $(seq 1 "${START_SECONDS:-10}"); do
  sleep 1
  if ! kill -0 "$pid" 2>/dev/null; then
    rc=0; wait "$pid" || rc=$?
    echo "Schnellbild ended by itself right after its start (status $rc)" >&2
    exit 1
  fi
done
kill "$pid"
wait "$pid" 2>/dev/null || true
echo "Schnellbild starts"
