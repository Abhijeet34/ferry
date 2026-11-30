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
elif [[ $device =~ ^[0-9A-F-]{36}$ ]]; then
  destination="platform=iOS Simulator,id=$device"
  export FERRY_SIM_UDID=$device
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
  export FERRY_SIM_UDID=$id
fi
# A simulator under test records Ferry's Paste from Other Apps as refused without showing the
# prompt (PBErrorDomain 13, measured 2026-11-30), and simctl privacy has no pasteboard service,
# so the grant is written to the simulator's own TCC store, which is read only at boot.
if [[ -n ${FERRY_SIM_UDID:-} ]]; then
  tcc=~/Library/Developer/CoreSimulator/Devices/$FERRY_SIM_UDID/data/Library/TCC/TCC.db
  grant="select auth_value from access where service='kTCCServicePasteboard' and client='com.halderworks.ferry'"
  if [[ -f $tcc && $(sqlite3 "$tcc" "$grant") != 2 ]]; then
    xcrun simctl shutdown "$FERRY_SIM_UDID" 2>/dev/null || true  # already shut down is fine
    sqlite3 "$tcc" "insert or replace into access (service, client, client_type, auth_value, auth_reason, auth_version, flags)
      values ('kTCCServicePasteboard', 'com.halderworks.ferry', 0, 2, 2, 1, 0)"
  fi
fi
# The app's package graph needs libtorrent, which a fresh clone has not built yet.
[[ -d FerryKit/Vendor/FerryLT.xcframework ]] || scripts/build-libtorrent.sh
[[ -d Vendor/python ]] || scripts/build-python.sh
out=${UITEST_OUT:-$(mktemp -d)}
# One build cache for every run: a cache per run left about 700 MB behind each time.
derived=${UITEST_DERIVED:-${TMPDIR:-/tmp}/ferry-uitest-derived}
port=8765
mkdir -p "$out"

# The seeder below writes its .torrent here; the server reads it when asked for /torrent/.
export FERRY_SEED_TORRENT="$out/seed/seed.torrent"
export FERRY_SEED_PACK_TORRENT="$out/seed-pack/seed.torrent"
python3 -I scripts/test-server.py "$port" "$host" 2>"$out/server.log" &
server=$!
# A seeder for the magnet tests: 24 MiB at 4 MiB a second, so its row is seen running.
(cd FerryKit && swift build --product ferry-seed >"$out/seed-build.log" 2>&1)
FerryKit/.build/debug/ferry-seed "$out/seed" Seeded-Sample.bin 24 4194304 >"$out/seed.magnet" 2>"$out/seed.log" &
seeder=$!
# And a folder of 3 files, 2 MiB each, for the file chooser.
FerryKit/.build/debug/ferry-seed "$out/seed-pack" Seeded-Pack 6 4194304 3 >"$out/seed-pack.magnet" 2>"$out/seed-pack.log" &
packer=$!
trap 'kill "$server" "$seeder" "$packer" 2>/dev/null || true' EXIT
for _ in $(seq 50); do curl -fsI "http://$host:$port/small/ready?mb=0.001" >/dev/null 2>&1 && break; sleep 0.1; done
for _ in $(seq 300); do [[ -s $out/seed.magnet && -s $out/seed-pack.magnet ]] && break; sleep 0.1; done
TEST_RUNNER_FERRY_MAGNET=$(head -1 "$out/seed.magnet")
export TEST_RUNNER_FERRY_MAGNET
# The pack's .torrent, which a test opens as Files would hand it to Ferry.
export TEST_RUNNER_FERRY_SEED_PACK_TORRENT=$FERRY_SEED_PACK_TORRENT
# And its magnet, whose file list a test fetches from the seeder in Add.
TEST_RUNNER_FERRY_PACK_MAGNET=$(head -1 "$out/seed-pack.magnet")
export TEST_RUNNER_FERRY_PACK_MAGNET

status=0
xcodebuild test -project Ferry.xcodeproj -scheme Ferry -destination "$destination" -allowProvisioningUpdates \
  -derivedDataPath "$derived" -resultBundlePath "$out/result.xcresult" "$@" >"$out/xcodebuild.log" 2>&1 || status=$?
grep -E "Test (Case|Suite).*(passed|failed)|error:|\*\* TEST" "$out/xcodebuild.log" | tail -40
mkdir -p "$out/shots"
xcrun xcresulttool export attachments --path "$out/result.xcresult" --output-path "$out/shots" >/dev/null 2>&1 || echo "no attachments exported"
echo "results in $out"
exit "$status"
