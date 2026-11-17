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
| HTTP engine | `FerryKit/Sources/FerryKit/SegmentedDownload.swift`, `Probe.swift`, `FileName.swift` | Probing and file names, ranged connections, `pwrite` into a preallocated file, work stealing, `If-Range` pinning, retry with connection back-off, checkpoints, checksum |
| Scheduler | `FerryKit/Sources/FerryKit/DownloadEngine.swift` | The queue: one download at a time by priority, `.partial/<id>` files, final names, states and errors in the store |
| Background hand-off | `FerryKit/Sources/FerryKit/RangeHandoff.swift` | The remaining ranges of one download, in 16 MiB chunks on a background `URLSession`, after the continued-processing task expires |
| Torrent engine | `spikes/libtorrent/` | libtorrent 2.0.15 behind a C shim; still a spike, joins `FerryKit` in Phase 4 |

## How a request flows

A link enters through `Store.add(url:)`, which accepts only `http(s)` with a host and `magnet`, and is stored as a `queued` download.
`DownloadEngine` takes it in priority order under a `BGContinuedProcessingTask`, probes it with a one-byte ranged `GET` for its length, validator and file name, and runs `SegmentedDownload` into `.partial/<id>`, which opens up to 16 ranged connections.
Each connection writes 1 MiB buffers at its own offset, and at most once a second the engine fsyncs and saves every range's flushed offset to the `segment` table, so a killed process resumes from there.
If the task expires, the engine stops after a last checkpoint and `RangeHandoff` gives the remaining ranges to a background `URLSession`; each finished chunk is written in place and recorded with `Store.markOnDisk`.
On success the file is checked against any supplied SHA-256 and moved to its final name.

## Constraints

- iOS allows no child processes and suspends apps in the background, so aria2 cannot be embedded; `docs/decisions/0002-background-execution.md` measured what keeps a transfer alive.
- Personal devices only: signing is the owner's paid developer account, and nothing here is App Store-reviewable.
- iOS 26 is the minimum, for `BGContinuedProcessingTask`.

## Known limits

- Battery cost of background downloading is unmeasured: the on-battery acceptance passes did not log the battery level (decision 0003).
- A background-session hand-off started after the app has left the screen is deferred by iOS; on battery it moved 0 bytes in 406 s, so an expiry in the background pauses the queue in practice (decision 0003).
- The connection limit only shrinks within a run: after a 403, 429, 503 or reset halves it, it does not grow back, so a server that throttled briefly stays at the lower count until the next run (`SegmentedDownload.retryOrFail`).
- The torrent engine has no HTTPS trackers until OpenSSL is built for iOS (decision 0001).
