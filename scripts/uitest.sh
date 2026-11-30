#!/usr/bin/env bash
# Runs the UI tests on a simulator against a local server that plays every download state.
# Usage: scripts/uitest.sh [simulator id or name, or a phone's UDID] [extra xcodebuild args, e.g. -only-testing:...]
# On a phone the server listens on the Mac's Wi-Fi address, which the phone must share.
set -euo pipefail
cd "$(dirname "$0")/.."

device=${1:-"iPhone Duo"}
shift || true
host=127.0.0.1
if [[ $device =~ ^[0-9A-F]{8}-[0-9A-F]{16}$ ]]; then
  destination="platform=iOS,id=$device"
  host=$(ipconfig getifaddr en0)
  export TEST_RUNNER_FERRY_SERVER="http://$host:8765"
elif [[ $device =~ ^[0-9A-F-]{36}$ ]]; then destination="platform=iOS Simulator,id=$device"
else
  # By name, two simulators can match (one per iOS version), and xcodebuild picks either; take
  # the one on the newest iOS so every run tests the same device.
  id=$(xcrun simctl list devices available -j | python3 -I -c '
import json, re, sys
name = sys.argv[1]
found = [(tuple(int(p) for p in m.groups()), d["udid"])
         for runtime, devices in json.load(sys.stdin)["devices"].items()
         if (m := re.search(r"SimRuntime\.iOS-(\d+)-(\d+)", runtime))
         for d in devices if d["name"] == name]
print(max(found)[1] if found else "")' "$device")
  [[ -n $id ]] || { echo "no available simulator named $device" >&2; exit 2; }
  destination="platform=iOS Simulator,id=$id"
fi
out=${UITEST_OUT:-$(mktemp -d)}
# One build cache for every run: a cache per run left about 700 MB behind each time.
derived=${UITEST_DERIVED:-${TMPDIR:-/tmp}/ferry-uitest-derived}
port=8765
mkdir -p "$out"

python3 -I scripts/test-server.py "$port" "$host" 2>"$out/server.log" &
server=$!
trap 'kill "$server" 2>/dev/null || true' EXIT
for _ in $(seq 50); do curl -fsI "http://$host:$port/small/ready?mb=0.001" >/dev/null 2>&1 && break; sleep 0.1; done

status=0
xcodebuild test -project Ferry.xcodeproj -scheme Ferry -destination "$destination" -allowProvisioningUpdates \
  -derivedDataPath "$derived" -resultBundlePath "$out/result.xcresult" "$@" >"$out/xcodebuild.log" 2>&1 || status=$?
grep -E "Test (Case|Suite).*(passed|failed)|error:|\*\* TEST" "$out/xcodebuild.log" | tail -40
mkdir -p "$out/shots"
xcrun xcresulttool export attachments --path "$out/result.xcresult" --output-path "$out/shots" >/dev/null 2>&1 || echo "no attachments exported"
echo "results in $out"
exit "$status"
