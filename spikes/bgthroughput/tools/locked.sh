#!/bin/zsh
# Locked-screen pass: each mode starts while the owner has the phone unlocked, then Auto-Lock
# (30 s) locks it for the rest of the window. Prints NEED_UNLOCK when it is waiting for the owner.
set -u
D=${DEVICE:?set DEVICE to the iPhone UDID from xcrun devicectl list devices}
B=com.halderworks.ferry.bgspike
U=https://github.com/ollama/ollama/releases/download/v0.40.16/ollama-linux-amd64-rocm.tar.zst
WINDOW=${WINDOW:-600}
OUT=${OUT:-$PWD/runs/locked}
mkdir -p $OUT

# Waits until a plain (non-terminating) launch succeeds, which only happens on an unlocked phone.
# Bringing BGSpike forward also lets a previous run that was suspended at its deadline finish.
wait_unlocked() {
  echo "$(date +%T) NEED_UNLOCK $1"
  until xcrun devicectl device process launch --device $D $B 2>&1 | grep -q '^Launched'; do sleep 10; done
  echo "$(date +%T) unlocked"
  sleep 15
}

for mode in ${=MODES:-continued audio bgsession}; do
  wait_unlocked "start $mode"
  for attempt in 1 2 3; do
    out=$(xcrun devicectl device process launch --device $D --terminate-existing $B -- -mode $mode -seconds $WINDOW -url $U -connections 8 2>&1 | tail -1)
    [[ $out == Launched* ]] && break
    echo "$(date +%T) launch attempt $attempt failed; retrying"; sleep 5
  done
  echo "$(date +%T) start $mode"
  sleep 15
  xcrun devicectl device process launch --device $D com.apple.mobilesafari >/dev/null 2>&1
  echo "$(date +%T) background $mode; phone should lock within 30 s"
  sleep $((WINDOW - 15 + 5))
done
wait_unlocked "finish last run"

xcrun devicectl device info files --device $D --domain-type appDataContainer --domain-identifier $B --subdirectory Documents 2>&1 \
  | awk '/run-/{print $1}' | while read f; do
    xcrun devicectl device copy from --device $D --domain-type appDataContainer --domain-identifier $B --source Documents/$f --destination $OUT/$f >/dev/null 2>&1
  done
echo "$(date +%T) done"
