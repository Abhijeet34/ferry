# Keep downloads running in the background with BGContinuedProcessingTask over the FerryKit engine

## Status

Accepted on 2026-11-17 by the builder, from the Phase 0 background-throughput spike; the owner confirmed the screen state for the one locked run the app could not log itself.
Battery cost is not yet measured; see Consequences.

## Context

[The spec](../spec/download-manager.md) goal 3 promises that downloads keep going after the user leaves the app, and [PLAN.md](../../PLAN.md) Phase 0 named this as the finding that could reshape the product.
The test app (`spikes/bgthroughput/`) ran each mode for a 600 s wall-clock window, sent itself to the background after about 16 s by opening Safari, and logged bytes once a second while its process was alive.
Setup: iPhone 13 (iPhone14,5), iOS 27.2, on the owner's home Wi-Fi, charging over USB, Low Power Mode off.
Source: a 1,053,876,146-byte GitHub release asset, 8 connections, re-downloaded in a loop.
Foreground reference on the same line over 30 s: 3.47 MiB/s on 1 connection, 4.07 MiB/s on 8.
Raw logs: [`data/0002/`](data/0002/).

## Options considered

Throughput is bytes moved after the app left the screen, divided by that time.

| Mode | Screen unlocked, another app in front | Screen locked |
|---|---|---|
| `plain`: FerryKit engine, no help | Suspended within seconds: 1.5 MiB in 590 s, and the open request had failed (`-1001`) on return | Not run; it already fails unlocked |
| `bgsession`: 8 ranged background `URLSession` tasks | A batch started in the foreground finished in the background at 3.85 MiB/s; the next batch, started while backgrounded, moved 0 bytes in 346 s | First batch 3.9 MiB/s; the batch started while backgrounded completed in 327 s at 3.07 MiB/s |
| `continued`: `BGContinuedProcessingTask` over the FerryKit engine | 2,281 MiB in 585 s, 3.90 MiB/s, never expired, longest sample gap 5.7 s | Locked for 473 s: 1,560 MiB, 3.30 MiB/s, never expired |
| `audio`: opt-in silent-audio keep-alive over the FerryKit engine | 2,238 MiB in 584 s, 3.83 MiB/s, longest sample gap 6.2 s | Locked for 558 s: 1,674 MiB, 3.00 MiB/s |

`continued` matched foreground speed unlocked, kept going locked, and started the next file in the queue by itself while backgrounded, which `bgsession` could not do while the phone was in use.
`bgsession` defers work it is handed from the background until the phone is idle; the locked run's second batch is consistent with that, but one run per condition cannot say what the rule is.
`audio` matched `continued` and needs no system grant, at the cost of an App Store-incompatible background mode and an audio session that a phone call takes over.

## Decision

Make `BGContinuedProcessingTask` over the FerryKit engine the default background path for every user-started download.
Keep the silent-audio keep-alive as the owner's opt-in setting from 2026-11-17, for the cases `continued` does not cover: an expired task, and torrents, whose peer sockets the engine must keep open.
Use background `URLSession` only as a handoff for a single in-flight HTTP item when the continued task expires, since it carries an already-started transfer at full speed but will not start the next item while the phone is in use.

## Consequences

The queue advances in the background with no special mode switched on, which is the behaviour a download manager needs.
Phase 2 must report progress to the task often enough that the scheduler never sees it as stalled; one MiB per unit worked in every run here.
Phase 2 needs an expiry path: save offsets, hand the in-flight item to a background session, and resume in the engine on return.

These results do not yet cover:
- Battery: every run was on USB power, so drain is unmeasured, and the scheduler may expire tasks sooner on battery or under thermal pressure.
- A torrent under `continued`.
- Cellular data.
- More than one run per condition.

The runs also surfaced engine requirements that are not about background execution:
- Public servers refused 8 parallel connections: Cloudflare and an Ubuntu mirror answered 403, OVH answered 429, and two Hetzner hosts dropped connections (`-1005`). The engine needs an adaptive connection count that backs off on 403, 429 and resets, plus a browser-like `User-Agent` option.
- iOS filed a `diskwrites_resource` report for the test app after about 2 GB of writes in 10 minutes. A report is not a kill, but heavy users will produce them.

## Confirmation

The spike's logs in [`data/0002/`](data/0002/) reproduce every number above through the summary script described in `spikes/bgthroughput/README.md`.
Phase 2's acceptance test repeats the `continued` row on battery, unlocked and locked, and fails if background throughput falls below 80 percent of foreground or the task expires within 10 minutes.

## Addendum, 2026-11-19: Stop on the banner pauses

iOS calls the continued task's `expirationHandler` both when the owner presses Stop on its banner and when it takes the time back, and offers no way to tell the two apart ([Apple forums 818889](https://developer.apple.com/forums/thread/818889), [805088](https://developer.apple.com/forums/thread/805088)).
The task's `progress.isCancelled` read `false` for the owner's Stop on the iPhone 13.
Every expiry logged on the phone that day was the owner's Stop.
Ferry therefore pauses every web download that is running or waiting on any expiry, keeps its bytes, and shows Resume.
The rejected alternative, handing off to the background session, kept downloading after Stop, with nothing in Ferry to resume.
The cost: if iOS itself ever ends the time, the owner returns to paused downloads, one tap from resuming.
The store stays open until the pauses are saved; closing it as the task ended refused every pause and the downloads started again on return.
The request is made when a run starts while Ferry is in use; a request made as the owner left was accepted but never run.
One banner covers the queue: the file's name for one download, "N downloads" for several, and the run's combined bytes as the subtitle.

## Addendum, 2026-11-30: an expiry while Ferry is in use is not Stop, and a stall ends the task first

Two corrections to the 2026-11-19 addendum, both from Ferry's event log on the iPhone 13.

iOS also expires the task while Ferry is on screen: 6 s into a task on 2026-11-22 and 9 s into one on 2026-11-30, both with bytes moving and `state=active`.
Stop on the banner needs the Lock Screen or Notification Center, so Ferry is not active then; an expiry while `UIApplication.applicationState` is `.active` is the system's.
Ferry now keeps downloading, ends the task and asks for a fresh one, at most every 30 s; every other expiry still pauses, as before.

iOS posts its own "Task Failed" entry, which the owner cannot swipe away, when a task reports no progress for about 30 s, whatever `setTaskCompleted` is passed ([Apple forums 808756](https://developer.apple.com/forums/thread/808756)).
Ferry reported only received bytes in MiB, so a retry wait, a server not answering, a checksum check of a large file or a link under 35 KB/s looked stalled, and the resulting expiry paused the queue.
Progress now counts checked bytes too, in KiB, and after 20 s without progress Ferry ends the task itself with a summary title; it asks again when bytes move while Ferry is open.

Confirmation: on the iPhone 13 a download whose server never answers, left in the background for 45 s, logged `continued-stalled` 21 s after the task began and no `continued-expired`, and came back unpaused (`testNothingMovingInTheBackgroundEndsQuietlyWithoutPausing`); `testAnExpiryWhileFerryIsInUseDoesNotPauseTheQueue` runs the expiry path while in use and the queue keeps downloading.

## Addendum, 2026-11-30: the keep-alive keeps a torrent running on the phone; its battery cost is still unmeasured

The keep-alive is built as "Keep going when iOS would stop", for torrents only ([PLAN.md](../../PLAN.md) Phase 4).
Setup: iPhone 13, iOS 27.2, home Wi-Fi, the Ubuntu 24.04.4 server image (3,405,469,696 bytes) as a magnet, no speed limit.
Raw log: [`data/0002/keepalive-torrent-2026-11-30.log`](data/0002/keepalive-torrent-2026-11-30.log).

- The torrent ran 86 s on screen, then the owner locked and unplugged the phone at 15:54:30; the keep-alive started at once.
- Locked, Ferry kept running for 10 min 10 s and the torrent finished at 16:04:40, with no store write refused.
- The keep-alive stopped as the torrent finished, and Ferry logged nothing more until the owner unlocked it at 16:14:43, so iOS suspended it as before.
- In an earlier run that day an audio interruption stopped the silence and Ferry took the session back 1 s later, mid-interruption; it now waits for the interruption to end.

The battery level read 1.00 in each of the 9 samples from unplugging to 16:03:39, so the run bounds nothing: it started full, and iOS shows a full battery for a while after unplugging.
The cost needs a run that starts below 90 percent and lasts an hour, with a torrent that lasts that long or sharing with no goal.
