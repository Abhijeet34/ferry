#!/bin/zsh
# Phase 2's acceptance test from decision 0002: Ferry's queue on battery, with the app in the
# background for 10 minutes, unlocked or locked. It fails if background throughput is below
# 80 percent of foreground, or if the continued-processing task expires.
#
#   DEVICE=<udid> scripts/acceptance.sh unlocked     Auto-Lock set to Never
#   DEVICE=<udid> scripts/acceptance.sh locked       Auto-Lock set to 30 seconds
#
# The phone must be unplugged (on battery) and reachable over the network; the script refuses a
# wired connection, because USB charges the phone. Results go to $OUT (default: a new temporary
# directory), one CSV per pass.
set -u
pass=${1:?usage: scripts/acceptance.sh unlocked|locked}
device=${DEVICE:?set DEVICE to the iPhone UDID}
url=${URL:-https://github.com/ollama/ollama/releases/download/v0.40.16/ollama-linux-amd64-rocm.tar.zst}
copies=${COPIES:-3}
foreground=${FOREGROUND:-60}
window=${WINDOW:-600}
out=${OUT:-$(mktemp -d "${TMPDIR:-/tmp}/ferry-acceptance.XXXXXX")}
app=com.halderworks.ferry
mkdir -p "$out"

transport=$(xcrun devicectl list devices --json-output /dev/stdout 2>/dev/null | python3 -c "
import json, sys
text = sys.stdin.read()
data = json.loads(text[text.index('{'):])
for dev in data['result']['devices']:
    if dev.get('hardwareProperties', {}).get('udid') == '$device':
        print(dev.get('connectionProperties', {}).get('transportType', 'unknown'))")
if [[ $transport != localNetwork ]]; then
  echo "refusing: the iPhone is connected as '$transport'; unplug it so it runs on battery" >&2
  exit 2
fi

launch() {
  for attempt in 1 2 3; do
    xcrun devicectl device process launch --device "$device" "$@" 2>&1 | tail -1 | grep -q '^Launched' && return 0
    echo "$(date +%T) launch attempt $attempt failed; retrying"
    sleep 5
  done
  return 1
}

echo "$(date +%T) $pass: starting; leave the phone alone until told otherwise"
launch --terminate-existing $app -- -ferryReset YES -ferryAdd "$url" -ferryAddCount "$copies" \
  -ferryLog YES -ferryMeasureSeconds $((foreground + window)) || exit 1
sleep "$foreground"
launch com.apple.mobilesafari || exit 1
echo "$(date +%T) $pass: in the background for ${window}s"
sleep $((window + 10))

if [[ $pass == locked ]]; then
  echo "$(date +%T) NEED_UNLOCK: unlock the phone so the log can be copied"
fi
until launch $app; do sleep 10; done
sleep 5

name=$(xcrun devicectl device info files --device "$device" --domain-type appDataContainer \
  --domain-identifier $app --subdirectory Library/Logs 2>/dev/null | awk '/run-ferry/{print $1}' | sort | tail -1)
xcrun devicectl device copy from --device "$device" --domain-type appDataContainer --domain-identifier $app \
  --source "Library/Logs/$name" --destination "$out/$pass-$name" >/dev/null || exit 1

python3 - "$out/$pass-$name" <<'EOF'
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1])))
t = lambda r: float(r["t_seconds"])
b = lambda r: int(r["bytes"])
bg = next(r for r in rows if r["note"] == "enter-background")
end = next((r for r in rows if r["note"].startswith("end ")), rows[-1])
fg_rate = b(bg) / t(bg) / 2**20
bg_rate = (b(end) - b(bg)) / (t(end) - t(bg)) / 2**20
expired = any(r["note"] == "continued-expired" for r in rows)
ratio = bg_rate / fg_rate if fg_rate else 0
ok = ratio >= 0.8 and not expired
print(f"foreground {fg_rate:.2f} MiB/s, background {bg_rate:.2f} MiB/s over {t(end) - t(bg):.0f} s, "
      f"ratio {ratio:.0%}, expired {expired}: {'PASS' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
EOF
result=$?
echo "log: $out/$pass-$name"
exit $result
