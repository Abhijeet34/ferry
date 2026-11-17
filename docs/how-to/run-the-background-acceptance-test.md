# Run the background acceptance test

Use this before closing Phase 2, and after any change to the engine, the runner or iOS, to prove decision 0002's bar on battery: background throughput at least 80 percent of foreground, and no expired task within 10 minutes.

## Before you start

- A Release build of Ferry is installed on the iPhone, as in [getting started](../getting-started.md).
- The iPhone is unplugged, on the same Wi-Fi as the Mac, and `xcrun devicectl list devices` still lists it; the script refuses a wired connection, because USB charges the phone.
- Low Power Mode is off and nobody uses the phone during a pass.
- About 3 GB is free on the phone; the next pass's reset deletes the files.

## Steps

1. Set Auto-Lock to Never, then run the unlocked pass, about 12 minutes:
   `DEVICE=<udid> scripts/acceptance.sh unlocked`.
1. Set Auto-Lock to 30 seconds, then run the locked pass, and unlock the phone when the script prints `NEED_UNLOCK`:
   `DEVICE=<udid> scripts/acceptance.sh locked`.
1. Copy both CSVs it names into `docs/decisions/data/` and record the two verdict lines in a decision record.

## Check it worked

Each pass ends with a line such as `foreground 3.90 MiB/s, background 3.80 MiB/s over 600 s, ratio 97%, expired False: PASS` and exits 0.

## If it did not work

- `refusing: the iPhone is connected as 'wired'`: unplug the cable; if the phone then disappears from `devicectl`, connect it once in Xcode's Devices window with "Connect via network" on.
- `ratio` below 80 percent with `expired False`: compare with decision 0002's `continued` rows before blaming the engine; a different network or server changes both rates.
- `expired True`: iOS took the time back; the log's `handoff` lines show the remaining ranges going to the background session.
