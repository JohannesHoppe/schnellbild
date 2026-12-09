#!/bin/bash
# Runs the SwiftPM unit tests. VLCKit is a binary framework linked into the
# module, but SwiftPM doesn't embed it into the .xctest bundle, and its
# install name is @loader_path/../Frameworks/…, so we copy it in before
# running, then test without rebuilding. The bundle's name depends on the
# toolchain (SchnellbildPackageTests.xctest, SchnellbildTests.xctest from
# Xcode 27's build system), so every test bundle the build made gets it.
#
# Arguments go to `swift test` (`--filter VideoFormatTests`). REPEAT=<n>
# runs them n times, stopping at the first failure.
#
# The tests run under a pseudo-terminal (`script`), so each line of their
# output reaches the log as it is written, not in blocks: a test that hangs
# is the last one "started". A run longer than UNIT_TEST_TIMEOUT seconds
# (default 1200) is taken for a hang: the test process's threads are
# sampled into the log (`sample`, macOS's own), then it is ended.
#
# COVERAGE=1 builds and runs them measuring code coverage and writes the
# summary per file to build/coverage/swift.json (`llvm-cov export
# -summary-only`, test code and the vendored sources left out), which
# Scripts/check_coverage.py holds to the minimums in
# Scripts/coverage-minimums.json.
set -euo pipefail
cd "$(dirname "$0")/.."

# A count that isn't one (empty, "20x", 0) would run the tests never or
# more than once and still end green
repeat="${REPEAT:-1}"
if ! [[ "$repeat" =~ ^[1-9][0-9]*$ ]]; then
    echo "!! REPEAT must be a whole number from 1, not '$REPEAT'" >&2
    exit 2
fi

./Scripts/fetch_vlckit.sh
# The camera RAW samples PictureDecoderTests decodes (test data, not in the app)
./Scripts/fetch_raw_samples.sh

coverage=()
case "${COVERAGE:-}" in
    "" | 0) ;;
    1) coverage=(--enable-code-coverage) ;;
    *) echo "!! COVERAGE must be 1 or empty, not '$COVERAGE'" >&2; exit 2 ;;
esac

swift build --build-tests ${coverage[@]+"${coverage[@]}"}
BIN="$(swift build --show-bin-path)"
# Every test bundle the build made (a directory with its executable)
bundles=()
for bundle in "$BIN"/*.xctest; do
    [ -d "$bundle/Contents/MacOS" ] || continue
    mkdir -p "$bundle/Contents/Frameworks"
    ditto "$BIN/VLCKit.framework" "$bundle/Contents/Frameworks/VLCKit.framework"
    bundles+=("$bundle")
done
if [ "${#bundles[@]}" -eq 0 ]; then
    echo "!! no test bundle in $BIN" >&2
    exit 1
fi
# This checkout's test bundles, for the watchdog
XCTEST="$BIN/[^ ]*\.xctest"

timeout="${UNIT_TEST_TIMEOUT:-1200}"

# One run of the tests; its status, or 124 after the timeout
run_tests() {
    script -q /dev/null swift test --skip-build ${coverage[@]+"${coverage[@]}"} "$@" < /dev/null &
    local tests=$!
    (
        sleep "$timeout"
        echo "!! the unit tests ran longer than $timeout s: the test that started last hangs" >&2
        # This checkout's test bundle only: other checkouts' runs go on
        for pid in $(pgrep -f -- "$XCTEST" || true); do
            echo "== threads of process $pid" >&2
            sample "$pid" 5 -mayDie >&2 2>&1 || true
        done
        touch "$BIN/.unit-tests-timed-out"
        pkill -f -- "$XCTEST" || true
        kill "$tests" 2>/dev/null || true
    ) &
    local watchdog=$!
    local status=0
    wait "$tests" || status=$?
    # The watchdog and its sleep
    pkill -P "$watchdog" 2>/dev/null || true
    kill "$watchdog" 2>/dev/null || true
    wait "$watchdog" 2>/dev/null || true
    if [ -e "$BIN/.unit-tests-timed-out" ]; then
        rm -f "$BIN/.unit-tests-timed-out"
        return 124
    fi
    return "$status"
}

rm -f "$BIN/.unit-tests-timed-out"
rm -f "$BIN/codecov/"*.profraw 2>/dev/null || true
for ((run = 1; run <= repeat; run++)); do
    [ "$repeat" -gt 1 ] && echo "=== run $run of $repeat"
    run_tests "$@"
done

if [ "${#coverage[@]}" -gt 0 ]; then
    mkdir -p build/coverage
    xcrun llvm-profdata merge -sparse "$BIN/codecov/"*.profraw -o build/coverage/swift.profdata
    objects=()
    for bundle in "${bundles[@]}"; do
        # The test binary, not its debug symbols (a .dSYM folder beside it)
        for executable in "$bundle/Contents/MacOS/"*; do
            [ -f "$executable" ] && [ -x "$executable" ] || continue
            objects+=(-object "$executable")
        done
    done
    # The first -object is the positional binary llvm-cov asks for
    xcrun llvm-cov export -summary-only -instr-profile build/coverage/swift.profdata \
        "${objects[@]:1}" \
        -ignore-filename-regex='(/Tests/|/UITests/|/Vendor/|/\.build/|/Native/CArchives/unrar/|/Native/CRaw/libraw/)' \
        > build/coverage/swift.json
    echo "== coverage summary: build/coverage/swift.json"
fi
