#!/bin/zsh
# Runs each BGSpike mode for a wall-clock window with the app in the background, then pulls the logs.
set -u
D=${DEVICE:?set DEVICE to the iPhone UDID from xcrun devicectl list devices}
B=com.halderworks.ferry.bgspike
U=https://github.com/ollama/ollama/releases/download/v0.40.16/ollama-linux-amd64-rocm.tar.zst
WINDOW=${WINDOW:-600}
OUT=${OUT:-$PWD/runs/unlocked}
mkdir -p $OUT

for mode in ${=MODES:-plain bgsession continued audio}; do
  echo "$(date +%T) start $mode"
  for attempt in 1 2 3; do
    out=$(xcrun devicectl device process launch --device $D --terminate-existing $B -- -mode $mode -seconds $WINDOW -url $U -connections 8 2>&1 | tail -1)
    echo "$out"
    [[ $out == Launched* ]] && break
    echo "$(date +%T) launch attempt $attempt failed; retrying"; sleep 5
  done
  sleep 15
  echo "$(date +%T) background $mode (open Safari)"
  xcrun devicectl device process launch --device $D com.apple.mobilesafari 2>&1 | tail -1
  sleep $((WINDOW - 15 + 5))
  echo "$(date +%T) foreground $mode"
  xcrun devicectl device process launch --device $D $B 2>&1 | tail -1
  sleep 20
done

xcrun devicectl device info files --device $D --domain-type appDataContainer --domain-identifier $B --subdirectory Documents 2>&1 \
  | awk '/run-/{print $1}' | while read f; do
    xcrun devicectl device copy from --device $D --domain-type appDataContainer --domain-identifier $B --source Documents/$f --destination $OUT/$f >/dev/null 2>&1
  done
echo "$(date +%T) done"
