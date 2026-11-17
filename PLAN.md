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

## Phase 3: app UI

Queue, add sheet with live probe, task detail with segment map, settings (active limit, speed limits, network policy), iPad layout.

Proof: XCUITest for add, pause, resume, remove; the accessibility checks in goal 13; a frame-rate trace with 10 active tasks.

## Phase 4: torrent engine

libtorrent XCFramework, Swift actor wrapper, magnet and `.torrent` add flow with file picker, piece map, resume data, tracker list refresh.

Proof: a local tracker plus seeder on this Mac serves a torrent the device completes with a SHA-256 match, then resumes after an app kill without a full recheck.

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
