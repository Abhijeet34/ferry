# Architecture

Ferry downloads files to an iPhone or iPad for one person, its owner: HTTP(S) links over several parallel connections, and torrents and magnet links through libtorrent, with downloads that keep going after the app leaves the screen.
`docs/spec/download-manager.md` owns the goals; this page describes the parts as built.

## Context

The owner adds links from the app; Share sheet, Shortcuts and deep-link entry points are later phases.
Ferry talks to the HTTP servers and torrent peers it downloads from, and optionally to an aria2 JSON-RPC endpoint on the owner's Mac (remote mode, not yet built).
Finished files are meant to appear in Files.app; that is not built yet.

## Parts

| Part | Path | Owns |
|---|---|---|
| App | `App/` | The SwiftUI shell; opens the store and posts suspend and resume notifications on scene phase |
| Store | `FerryKit/Sources/FerryKit/Store.swift` | The SQLite database (GRDB) in the app group, shared with future extensions: downloads, segments, migrations |
| HTTP engine | `FerryKit/Sources/FerryKit/SegmentedDownload.swift`, `Probe.swift` | Probing, ranged connections, `pwrite` into a preallocated file, work stealing, `If-Range` pinning |
| Torrent engine | `spikes/libtorrent/` | libtorrent 2.0.15 behind a C shim; still a spike, joins `FerryKit` in Phase 4 |

## How a request flows

A link enters through `Store.add(url:)`, which accepts only `http(s)` with a host and `magnet`, and is stored as a `queued` download.
The scheduler (Phase 2) starts it under a `BGContinuedProcessingTask` and runs `SegmentedDownload`, which probes the URL with a one-byte ranged `GET`, preallocates the file and opens up to 16 ranged connections.
Each connection writes 1 MiB buffers at its own offset; the segment's flushed offset goes to the `segment` table, so a killed process resumes from there.

## Constraints

- iOS allows no child processes and suspends apps in the background, so aria2 cannot be embedded; `docs/decisions/0002-background-execution.md` measured what keeps a transfer alive.
- Personal devices only: signing is the owner's paid developer account, and nothing here is App Store-reviewable.
- iOS 26 is the minimum, for `BGContinuedProcessingTask`.

## Known limits

- Battery cost of background downloading is unmeasured: every 2026-11-17 run was on USB power (decision 0002).
- The connection limit only shrinks within a run: after a 403, 429, 503 or reset halves it, it does not grow back, so a server that throttled briefly stays at the lower count until the next run (`SegmentedDownload.retryOrFail`).
- The torrent engine has no HTTPS trackers until OpenSSL is built for iOS (decision 0001).
