#!/bin/bash
# Runs the spike on an iOS Simulator: one launch with no JS challenge provider;
# two with the JavaScriptCore provider that also download and mux, without and
# with the DASH header fixup; and a last JavaScriptCore launch that times a
# warm bytecode cache. Moves each launch's JSON results and muxed file to
# $OUT/<launch>/.
#
#   OUT=<dir> [SIM=<udid>] [URL=<page>] tools/run-sim.sh
#
# Without SIM it creates an iPhone 17 on the iOS 27.2 runtime and deletes it at
# the end. Run outside the agent sandbox, after ./build.sh simulator.
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${FERRY_YTDLP_WORK:-${TMPDIR:-/tmp}/ferry-ytdlp}"
APP="$WORK/derived/Build/Products/Debug-iphonesimulator/YTSpike.app"
BUNDLE=com.halderworks.ferry.ytspike
URL="${URL:-https://www.youtube.com/watch?v=aqz-KE-bpKQ}"
: "${OUT:?set OUT to a results folder}"
mkdir -p "$OUT"

created=""
if [ -z "${SIM:-}" ]; then
    SIM=$(xcrun simctl create ferry-ytdlp-spike com.apple.CoreSimulator.SimDeviceType.iPhone-17 \
        com.apple.CoreSimulator.SimRuntime.iOS-27-2)
    created="$SIM"
    echo "created simulator $SIM"
fi
cleanup() {
    if [ -n "$created" ]; then
        # Best effort: a failed delete leaves a stray simulator, not a wrong result.
        xcrun simctl shutdown "$created" 2>/dev/null || true
        xcrun simctl delete "$created" || true
        echo "deleted simulator $created"
    fi
}
trap cleanup EXIT

xcrun simctl bootstatus "$SIM" -b >/dev/null
xcrun simctl install "$SIM" "$APP"

launch() { # name, then app arguments
    local name=$1
    shift
    echo "launch $name: $*"
    local started=$SECONDS
    xcrun simctl launch --console-pty --terminate-running-process "$SIM" "$BUNDLE" -exit YES -url "$URL" "$@" \
        >"$OUT/$name.console.log" 2>&1
    echo "  $name took $((SECONDS - started)) s"
    local docs
    docs="$(xcrun simctl get_app_container "$SIM" "$BUNDLE" data)/Documents"
    mkdir -p "$OUT/$name"
    mv "$docs"/*.json "$OUT/$name/"
    if [ -f "$docs/muxed.mp4" ]; then
        mv "$docs/muxed.mp4" "$OUT/$name/"
    fi
}

launch none -mode none
launch jsc-nofixup -mode jsc -mux YES -fixup NO
launch jsc -mode jsc -mux YES
launch jsc-warm -mode jsc
du -sk "$APP" >"$OUT/app-size.txt"
