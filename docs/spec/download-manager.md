# Ferry: a native iOS download manager

Status: accepted 2026-11-17 by the owner, with personal-use scope, iOS 26 minimum, the name Ferry, an opt-in background keep-alive and a paid developer account.

## Summary

Ferry is a native iOS and iPadOS download manager in the spirit of Motrix, rebuilt for the platform rather than ported.
Motrix is Electron plus Vue around an aria2 sidecar process ([README][motrix]); none of that runs on iOS, which allows no child processes and suspends apps in the background.
Ferry is for the owner's own devices only, never the App Store, which removes App Review as a constraint: on-device BitTorrent, App Transport Security exceptions and background keep-alive techniques are all on the table.
The value is a native engine that works inside iOS's execution rules: segmented HTTP(S) downloads that survive backgrounding, a BitTorrent engine, a queue the system can show and resume, and entry points from Safari, Share, Shortcuts and Files.
An optional remote mode drives aria2 or Motrix on the owner's Mac for the always-on, desktop-class jobs a phone should not run.

## Goals

Each goal is checkable; the work plan, `docs/PLAN.md`, names the test that proves it.

1. Download any HTTP(S) URL with 1 to 16 parallel range connections, falling back to one connection when the server lacks `Accept-Ranges`.
1. Produce a file byte-identical to the source (SHA-256 match), including after pause, resume, app kill and device reboot.
1. Keep downloading after the user leaves the app, and report what the system actually allowed (measured, not assumed; see Phase 0).
1. Probe a URL before starting: size, filename from `Content-Disposition` (RFC 6266 and RFC 2047), resumability, and server-side range support.
1. Download torrents and magnet links on the device, with selective file download, DHT, peer exchange, encryption and an auto-refreshed tracker list (Motrix's BitTorrent set).
1. Queue with a configurable active limit (Motrix allows 10), priorities, per-task and global speed limits, and Wi-Fi-only or cellular policy.
1. Add downloads from the Share sheet, a paste button, `ferry://` and `magnet:` links, `.torrent` files opened from Files, Shortcuts (App Intents) and a Control Center control.
1. Show progress outside the app in a Live Activity and Dynamic Island, and notify on completion or failure.
1. Store finished files where Files.app can see and open them, with optional delete-file-on-remove (a Motrix feature).
1. Verify a checksum when the user supplies one.
1. Remote mode: list, add, pause and remove tasks on a remote aria2 JSON-RPC endpoint.
1. Hold the UI at 120 Hz on a ProMotion device while 10 tasks run, with progress updates throttled to what the eye can read.
1. Pass VoiceOver, Dynamic Type up to AX5, and Reduce Motion checks on every screen.

## Non-goals

- App Store or public distribution: personal devices only, installed from Xcode or internal TestFlight.
- Bundling aria2 on the device: its licence is no longer the blocker for personal use, but it owns its own sockets, cannot use background `URLSession`, and stops on every suspend; libtorrent plus a native HTTP engine covers its job.
- On-device FTP: `URLSession` FTP is deprecated since iOS 16, cannot resume and cannot run in a background session ([Apple forums][ftp]). Remote mode covers it.
- Media stream ripping (HLS, DASH, site extractors): a different product.
- A browser: Ferry receives links, it does not render pages.
- UPnP, tray, Touch Bar and the other desktop-only Motrix features.

## Proposed design

### Stack

| Concern | Choice | Why |
|---|---|---|
| Language | Swift 6.4, strict concurrency on | Data races in a byte-pushing engine are compile errors, not field bugs |
| UI | SwiftUI with Observation, UIKit only where SwiftUI lacks a control | Native look including Liquid Glass, iPad multi-column for free |
| Min OS | iOS 26 (owner decision) | `BGContinuedProcessingTask` arrived in iOS 26 and is the cleanest background tool for user-started work |
| Persistence | SQLite through GRDB (MIT) in the app group container | WAL lets the app, Share extension and widgets read and write one store safely; explicit migrations; `ValueObservation` drives the UI |
| HTTP | `URLSession` only | HTTP/2 and HTTP/3, proxies, TLS and background transfer come from the OS |
| BitTorrent | libtorrent-rasterbar 2.x (BSD-3-Clause), built as an XCFramework, called through Swift C++ interop | The engine iTorrent uses on iOS; mature DHT, PEX, encryption and selective download |
| Live progress | ActivityKit, WidgetKit, App Intents | System surfaces are what the user sees while backgrounded |
| Project | Xcode project with synchronized folders, plus a local Swift package for the engine | No generator dependency; engine tests run with `swift test` on macOS without a simulator |
| Tests | Swift Testing; XCUITest for flows | Engine tests hit a real local range server and a local tracker, not mocks |

### Layers

```text
App (SwiftUI)          Queue, Add, Detail, Settings, Remote
  |  observes
Store (GRDB)           tasks, segments, torrents, settings, remotes   <- also read by extensions
  |  written by
Scheduler (actor)      active limit, priority, policy (Wi-Fi, Low Power), speed limits
  |  drives
Engines                HTTPEngine  |  TorrentEngine (libtorrent)  |  RemoteEngine (aria2 JSON-RPC)
  |
Platform               URLSession foreground + background sessions, BGContinuedProcessingTask, opt-in keep-alive, ActivityKit
```

The engine package (`FerryKit`) holds Store, Scheduler and every engine and imports no UIKit or SwiftUI, so its logic is testable from the command line.
Each engine conforms to one small protocol (`start`, `pause`, `remove`, an `AsyncStream` of progress), which has three real implementations, so the protocol earns its place.

### HTTP engine

1. Probe with `HEAD`, falling back to `GET` with `Range: bytes=0-0` because many servers answer `HEAD` wrongly.
1. Preallocate the target file at its final size, then split it into segments; each connection writes at its own offset through a buffered `FileHandle`, flushing in 1 MiB chunks.
1. Persist each segment's committed offset after each flush, so a kill loses at most one buffer per connection.
1. When a segment finishes early, split the largest remaining segment (work stealing), which keeps all connections busy to the end.
1. Pin resume to the `ETag` or `Last-Modified` seen at probe time; on mismatch, restart rather than splice two versions of a file.
1. Retry transient failures with capped exponential backoff and jitter; treat 4xx other than 408 and 429 as final.
1. On backgrounding, keep running under `BGContinuedProcessingTask` or hand remaining segments to a background `URLSession` as range download tasks and splice their temp files on completion; Phase 0 measures which wins.
1. Sanitize every filename (path traversal, reserved names, length) before it touches disk.

### Torrent engine

libtorrent runs in-process on its own threads; a thin Objective-C++ or C++-interop shim exposes add, pause, remove, file priorities and a polled status snapshot to a Swift actor.
Resume data is saved to the app group on every state change and on backgrounding, so a suspend or kill resumes without re-checking pieces.
Peer sockets do not survive suspension, so background torrenting depends on the opt-in keep-alive setting; with it off, torrents pause when the app leaves the foreground and resume on return.

### Remote engine

A JSON-RPC client over WebSocket (with HTTP fallback) for aria2's RPC interface, which Motrix itself uses.
Secrets go in the Keychain.

### UX principles

- The add sheet probes as you paste, so the user sees name, size and resumability (or a torrent's file list to pick from) before tapping Download.
- The task detail shows a live segment map: one bar per HTTP connection, or a piece map for a torrent; this is the app's signature visual and also a debugging aid.
- The queue is three sections (Active, Waiting, Done), with swipe actions and multi-select; iPad gets a sidebar and a detail column.
- Speeds use a smoothed rate, not instantaneous bytes, so numbers stop flickering.
- Every error names the cause and the next action ("Server stopped supporting resume; restart from 0?"), never a raw code.

## Alternatives considered

| Alternative | Why it lost |
|---|---|
| Compile aria2 as `libaria2` into the app | It cannot use background `URLSession` and stops on every suspend; libtorrent is the stronger torrent core and `URLSession` the stronger HTTP core on iOS |
| React Native, Flutter or a Tauri port of Motrix | The hard parts are background execution and system surfaces, which are native APIs in every case; a bridge adds weight and buys nothing |
| SwiftData | Shared access across app and extensions and predictable migrations are weaker than GRDB on SQLite |
| One background `URLSession` task per download (the simple design) | No parallel connections and the system may defer it; it stays as the fallback path, not the design |
| libcurl for FTP | A C dependency for a protocol Apple tells developers to leave; remote mode covers FTP |

## Risks and open questions

| Item | Kind | Owner |
|---|---|---|
| Background keep-alive: decided 2026-11-17 as an opt-in setting, off by default, using the silent-audio background mode; Phase 0 measures its battery cost | Decided | Owner |
| Signing: decided 2026-11-17 as the owner's paid developer account; the team id is still needed for device builds | Prerequisite | Owner |
| Background throughput is the product's core promise and is unmeasured | Risk, retired by Phase 0 | Builder |
| libtorrent and its Boost and OpenSSL dependencies must cross-compile for arm64 iOS | Risk, retired by Phase 0 | Builder |
| Servers that throttle or ban many connections from one client; default to 8, cap at 16 | Risk | Builder |
| The CoreSimulator service did not start inside the agent sandbox on 2026-11-17, so simulator runs need an unsandboxed command or a device | Risk | Builder |

[motrix]: https://github.com/agalwood/Motrix
[ftp]: https://developer.apple.com/forums/thread/97469
