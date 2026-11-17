# Report queue-wide progress, and treat the background hand-off as best effort

## Status

Accepted on 2026-11-17 by the builder, from Phase 2's acceptance passes; the owner unplugged the phone and set Auto-Lock for each pass.
The battery percentage used was not logged; see Consequences.

## Context

[Decision 0002](0002-background-execution.md) chose `BGContinuedProcessingTask` over the FerryKit engine from runs on USB power, and set Phase 2's bar: on battery, background throughput at least 80 percent of foreground, and no expired task within 10 minutes, unlocked and locked.
`scripts/acceptance.sh` runs that bar against the shipped app: three copies of a 1,053,876,146-byte GitHub release asset queued, 60 s in the foreground, then 600 s with Safari in front.
Setup: iPhone 13 (iPhone14,5), iOS 27.2, unplugged and reached over Wi-Fi, home network, Low Power Mode off.
Raw logs: [`data/0003/`](data/0003/).

The first unlocked pass failed: the task expired 273 s into the run, 23 s after the first download finished (`unlocked-before-fix.csv`).
The app reported progress per download, so the progress the system watched fell from about 1005 MiB to 0 when the queue moved on.
After the expiry the app handed the remaining ranges to a background `URLSession` from the background, and they moved 0 bytes in the 406 s left.
On USB power earlier the same day, a hand-off started while the app was on screen delivered all 64 chunks of a file, and the file pulled off the phone matched ollama's published SHA-256.

## Options considered

| Option | Gives | Costs |
|---|---|---|
| Report progress per download, as before | Nothing over the alternative | iOS expired the task when progress fell |
| Report the whole queue's bytes, never decreasing | The task ran the full window in both passes | A total that grows as later downloads are probed |
| Rely on the hand-off when the task expires | Keeps a transfer alive after an expiry | iOS defers a hand-off made from the background: 0 bytes in 406 s |
| Drop the hand-off | Less code | Loses a transfer the system does start, such as one handed off on screen or later on Wi-Fi and power |

## Decision

Report the queue's total bytes as the task's progress and never let it decrease, which kept the task alive for the whole 600 s in both passes:

| Pass | Foreground | Background | Ratio | Expired |
|---|---|---|---|---|
| Unlocked (`unlocked.csv`) | 2.16 MiB/s | 3.10 MiB/s over 598 s, 2.09 GB | 143 percent | No |
| Locked (`locked.csv`) | 4.10 MiB/s | 3.55 MiB/s over 598 s, 2.49 GB; 3.59 MiB/s while locked | 86 percent | No |

Keep the hand-off as best effort rather than the safety net 0002 described: it costs nothing when iOS defers it, because the runner cancels only chunks that never started, and it keeps whatever the system does transfer.
The opt-in silent-audio keep-alive from 0002 remains the cover for long runs, and arrives with the Phase 3 settings screen.

## Consequences

- Phase 2's acceptance bar is met on battery, unlocked and locked.
- An expiry while the app is in the background now pauses the queue in practice, until the owner returns or the system runs the deferred chunks; the event log shows which.
- Battery cost is still not a number: neither pass logged the battery level, so how much a 10-minute run spends is unknown.
- Foreground rates include each run's start-up, which is why the unlocked foreground figure is lower than the locked one on the same line.

## Confirmation

`scripts/acceptance.sh unlocked` and `scripts/acceptance.sh locked`, run as in [the how-to guide](../how-to/run-the-background-acceptance-test.md), each print `PASS` and exit 0; repeat them after any change to the engine, `App/BackgroundRunner.swift` or iOS.
