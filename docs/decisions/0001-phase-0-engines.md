# Build Ferry on a URLSession segment engine and libtorrent through a C shim

## Status

Accepted on 2026-11-17 by the builder, for the two Phase 0 spikes that ran on the Mac.
The third spike, background throughput on a device, is open and will be recorded separately.

## Context

[PLAN.md](../../PLAN.md) Phase 0 asks three questions that could reshape the product; two need no device.
Can a preallocated file written with `pwrite` from 1 MiB buffers keep up with 8 connections?
Does libtorrent-rasterbar build for iOS arm64 and can Swift call it?
Both ran on 2026-11-17 with Xcode 27.2 and Swift 6.4.2 on an arm64 Mac.

## Options considered

| Question | Option | Cost | Gives |
|---|---|---|---|
| HTTP write path | `pwrite` at absolute offsets from per-segment 1 MiB buffers | Small; no shared file position | Segments cannot race on a seek |
| HTTP write path | One `FileHandle` with `seek` then `write` | Needs a lock around every write | Nothing over `pwrite` |
| Swift to libtorrent | Swift C++ interop on libtorrent headers | Fails: 10 errors in `boost/asio/detail/impl/socket_ops.ipp` (`__sized_by` mismatch), and unusable APIs once worked around | Would avoid a shim |
| Swift to libtorrent | Flat C shim (`spikes/libtorrent/shim/ferry_lt.h`) | 201 lines of C++ that catch every exception into an error code | Works today on all three slices |
| Crypto backend | CommonCrypto (`TORRENT_USE_COMMONCRYPTO=1`), no OpenSSL | Loses HTTPS trackers, HTTPS web seeds and SSL torrents | No OpenSSL cross-build; peer encryption still works through libtorrent's own RC4 and Diffie-Hellman |
| Crypto backend | OpenSSL cross-built for iOS | About half a day, plus keeping it patched | HTTPS trackers back |

## Decision

Keep the `pwrite` segment engine: in release mode it moved 1 GiB over 8 loopback connections in 1.63 s (629 MiB/s) with a SHA-256 match, far above any phone link.
Keep libtorrent 2.0.15 with Boost 1.92.0 behind the flat C shim, because interop does not compile against Boost.Asio today.
Start with CommonCrypto and add OpenSSL in Phase 4, because an auto-refreshed tracker list is mostly HTTPS and losing those trackers would hurt peer discovery.

## Consequences

The engine package is testable with `swift test` on macOS; both suites need `--disable-sandbox` inside the agent sandbox, because SwiftPM's manifest sandbox cannot nest.
The libtorrent XCFramework is 15 MB per slice before dead-code stripping, and a clean build of all three slices takes 209 s.
Every new libtorrent call needs a shim function; the shim stays the only C++ the app sees.
`xcodebuild` package resolution fails inside the agent sandbox for the same nesting reason, so Xcode builds run outside it.
No Instruments profile was taken; main-thread freedom holds by construction (all engine work runs on a private serial delegate queue), not by measurement.

## Confirmation

`swift test --disable-sandbox` in `FerryKit/`: 8 tests pass, covering identical output at 1, 4, 8 and 16 connections, fallback without ranges, refusal on a changed ETag, and tail stealing.
`swift test --disable-sandbox` in `spikes/libtorrent/`: 2 tests pass; a 20 MiB transfer between two loopback sessions matches SHA-256, and removing the peer connection makes it time out, so the pass is real.
`vtool -show-build` on the iOS link probe reads `platform IOS`, `minos 26.0`, with 8,091 libtorrent symbols.
