# Ferry work plan

Status: approved 2026-11-17 by the owner.
Scope is [the spec](docs/spec/download-manager.md); each phase ends with a demo and the named proof, and the next phase starts only after it passes.

## Phase 0: spikes that can kill the design

| Spike | Question | Proof |
|---|---|---|
| Background throughput | Which keeps a 2 GB download moving after the app is backgrounded for 10 minutes: `BGContinuedProcessingTask` with foreground segments, background `URLSession` range tasks, or the opt-in silent-audio keep-alive? | Bytes per second over time on a real device for each, with battery drain, recorded in `docs/decisions/` |
| Segmented write path | Does preallocate plus offset writes with 1 MiB buffers sustain line rate at 8 connections without main-thread work? | Local range server, 1 GiB file, SHA-256 match, Instruments time profile |
| libtorrent build | Does libtorrent-rasterbar 2.x build for arm64 iOS and link through Swift's C++ interop? | A magnet fetches its metadata and downloads a public-domain test torrent on a device |

If background throughput is poor in every mode, the plan stops and the spec changes; this is the one finding that reshapes the product.

### Phase 0b: media-link spike, run alongside Phase 3a

The owner asked for yt-dlp support on 2026-11-18; it can kill or reshape Phase 4b, so it is measured before any of it is built.

| Question | Proof |
|---|---|
| Does yt-dlp run in-process on iOS inside an embedded CPython (BeeWare `Python-Apple-support`, PEP 730), with no subprocess? | A public-domain test video's metadata and format list come back on the iPhone 13 |
| Can YouTube's JavaScript challenge be solved without an external runtime, which iOS cannot launch, through a yt-dlp challenge-provider plugin that calls JavaScriptCore? | Full format list, not the reduced no-runtime list, for the same video |
| Can Ferry's own HTTP engine download the chosen MP4 video and M4A audio streams, and AVFoundation mux them without ffmpeg? | The muxed file plays in Files.app; its size and the added app size are recorded |

Kill rule: if any row fails, media links move to the remote mode in Phase 6 (yt-dlp on the Mac), recorded in `docs/decisions/`.

Result, 2026-11-17: all three spikes passed except battery cost, which needs an unplugged run; see [0001](docs/decisions/0001-phase-0-engines.md) and [0002](docs/decisions/0002-background-execution.md).

## Phase 1: foundations

1. Repository through `repo-standard new` (private), Xcode project, `FerryKit` package, CI running `swift test` and an iOS build.
1. GRDB store with migrations in the app group container; schema for tasks, segments, torrents, settings.
1. Local range test server (a small script in `Tests/Support`) honouring `Range`, `ETag`, slow and failing modes.

Proof: CI green; a migration test opens a v1 database with v2 code.

## Phase 2: HTTP engine

Probe, segmentation, work stealing, persistence, resume, retry, checksum, filename sanitizing, the Phase 0 background mode.

Proof: tests against the local server for spec goals 1, 2, 4 and 10, including kill-and-resume mid-segment and an `ETag` change between runs.

Result, 2026-11-17: passed; 47 tests in `scripts/check.sh`, and on battery the background ran at 143 percent of foreground unlocked and 86 percent locked with no expiry; the battery level used was not logged; see [0003](docs/decisions/0003-background-acceptance.md).

## Phase 3a: app UI

Built to the approved high-fidelity design (Harbour): Queue, Finished, task detail, add sheet with live probe, settings, search, first run, iPad split view.
The design replaced the spec's segment map with one connections line and moved search to a tab-bar button; the spec is updated to match.

1. Schema v3: `startedAt`, `finishedAt`, `attempts`, `host`, and the server's reply capped at 4 KB, because the design shows each of them.
1. Long lists: a composite index on `(state, finishedAt DESC, id)`; Finished loads in keyset pages of 100 and observes only the loaded window; Queue loads whole, since the scheduler bounds it.
1. Search: an FTS5 external-content table over name and host, kept in step by triggers, prefix-matching as the owner types.
1. Touch: every target at least 44 by 44 points with 8 points between neighbours, whole rows tappable, no target closer than 16 points to a screen edge.
1. States: loading, waiting, empty, no-match, long error and finished, as drawn; one arrival moment when a download finishes (the ferry docks, a success haptic), and nothing louder.
1. Gaps the design left: Remove asks whether to delete the file too (goal 9) and offers Undo; the add sheet takes an optional SHA-256, since goal 10 checks only a supplied checksum; a disk-full state; a duplicate-link warning.
1. Glass: system Liquid Glass with a light harbour-navy tint on bars, falling back to solid fills under Reduce Transparency and Increase Contrast.

Proof:

- XCUITest for add, pause, resume, remove and search.
- The accessibility checks in goal 13, plus Voice Control by visible name and Full Keyboard Access on iPad.
- A seeded store of 20,000 finished downloads: first frame of Finished, scrolling and search each inside the budgets in goal 12, measured with Instruments on the iPhone 13.
- A migration test opening a v2 database with v3 code.

## Phase 3b: queue controls

Parallel-download limit, per-task and global speed limits, Wi-Fi-only and cellular policy, priorities.

Proof: tests against the local range server for each limit, and a frame-rate trace with 10 active tasks.

## Phase 4: torrent engine

libtorrent XCFramework, Swift actor wrapper, magnet and `.torrent` add flow with file picker, piece map, resume data, tracker list refresh.

Proof: a local tracker plus seeder on this Mac serves a torrent the device completes with a SHA-256 match, then resumes after an app kill without a full recheck.

## Phase 4b: media links

Paste or share a page link (YouTube and the other sites yt-dlp supports) and download the media through the Phase 0b route.
The add sheet shows title, length and a short list of formats instead of a file size; extraction runs again before any resume, because stream links expire.

Proof: three sites from yt-dlp's supported list complete on the device with a playable file, and one is resumed after an app kill.

## Phase 5: system surfaces

Live Activity and Dynamic Island, notifications, Share extension, App Intents and Shortcuts, Control Center control, `ferry://` and `magnet:` handling, Files.app visibility.

Proof: each entry point adds a task end to end on a device, recorded as a screen capture.

## Phase 6: remote mode

aria2 JSON-RPC client, remote list and add (URL, torrent file, magnet), Keychain-held secret, connection health.

Proof: drives a local `aria2c --enable-rpc` and Motrix on this Mac through add, pause, remove.

## Phase 7: install on the owner's devices

Signed build on iPhone and iPad through Xcode or internal TestFlight, a one-page install and re-sign note in `docs/`.

Proof: the build runs a 30-minute mixed HTTP and torrent session on each device.

## Out of scope for this plan

Everything listed under non-goals in the spec; any of it returns as a new proposal, not a mid-phase addition.
