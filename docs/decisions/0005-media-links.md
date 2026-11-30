# Extract media links in-process with yt-dlp, JavaScriptCore and AVFoundation

## Status

Accepted on 2026-11-19 by the builder for the iOS Simulator, where all three Phase 0b rows passed.
The device row, on the owner's iPhone 13, has not run: the phone was busy with other tests that night.
The kill rule is not triggered on the simulator; the device row decides it.

## Context

[PLAN.md](../../PLAN.md) Phase 0b asks three questions before any of Phase 4b is built, with a kill rule: if any row fails, media links move to the remote mode in Phase 6.
The spike is [`spikes/ytdlp/`](../../spikes/ytdlp/); its README pins every dependency with its SHA-256 and licence.
Setup: Xcode 27.2 on macOS 27.2 (arm64); an iPhone 17 simulator on the iOS 27.2 runtime, created for the run and deleted after it; CPython 3.14.10 from BeeWare Python-Apple-support `3.14-b14`; yt-dlp 2026.10.26 with yt-dlp-ejs 0.8.0 and certifi 2026.10.23.
Test video: Big Buck Bunny by the Blender Foundation, `aqz-KE-bpKQ`, 635 s, which YouTube labels "Creative Commons Attribution license (reuse allowed)".
Raw data: [`data/0005/`](data/0005/); `launches.csv` summarises all ten simulator launches, and the signed stream URLs are redacted because they carry the client's IP address.

Since late 2025 yt-dlp solves YouTube's signature and `n` challenges with EJS: solver scripts from the `yt-dlp-ejs` package, run in an external runtime (deno by default; node, QuickJS and bun on request) that yt-dlp starts as a child process.
Without a runtime, yt-dlp 2026.10.26 warns that extraction "has been deprecated, and some formats may be missing" and asks YouTube only as the `visionos` client; with any available challenge provider it asks as `tv_samsung`, `visionos` and `web` (`_get_requested_clients` in `yt_dlp/extractor/youtube/_video.py`).
iOS cannot start a child process, so the question is whether a provider can run the same scripts in-process.

## Options considered

| Question | Option | Gives | Costs |
|---|---|---|---|
| Python on iOS | BeeWare Python-Apple-support `3.14-b14` (PEP 730 build) | yt-dlp runs in the app's own process | 92,188 KiB on disk; a build phase that turns each extension module into a framework |
| Python on iOS | `3.15-b3`, published the same day | A newer CPython | yt-dlp 2026.10.26 declares support up to 3.14 |
| JS challenge | No runtime | Nothing to add | 53 formats instead of 61; deprecated by yt-dlp |
| JS challenge | deno or node | yt-dlp's default path | Impossible: iOS cannot start a child process |
| JS challenge | `ferry_jsc.py`: subclass yt-dlp's `EJSBaseJCP`, run the solver in a `JSGlobalContext` through JavaScriptCore's C API over `ctypes` | Same scripts and hash checks as deno; 113 lines; no Swift bridge | Depends on `jsc._builtin.ejs`, which yt-dlp's EJS wiki calls private |
| JS challenge | yt-dlp-apple-webkit-jsi, the third-party plugin yt-dlp's EJS wiki lists | Someone else maintains it | Not evaluated; its age, licence and design were not checked |
| Mux | `AVMutableComposition` and a passthrough `AVAssetExportSession` alone | No new code | Wrong: a 634.6 s stream loads as 1269.1 s |
| Mux | The same, after `DashFixup.swift` zeroes the durations the DASH `moov` declares | Correct timing; 91 lines of Swift | A header patch to keep in step with what YouTube serves |
| Mux | ffmpeg | Handles anything | Not tried: the question was whether it can be avoided |

## Decision

Build Phase 4b in-process: CPython 3.14 and yt-dlp inside the app, the JavaScriptCore challenge provider, FerryKit's `SegmentedDownload` for the streams, and AVFoundation with the DASH fixup for the mux.

| Row | Measured on the simulator | Verdict |
|---|---|---|
| 1. yt-dlp in-process | 10 of 10 launches returned title, duration, licence and the format list; each reported `sys.platform` `ios`, `same_process` true (Python's pid equals the app's) and `subprocess._can_fork_exec` false | Pass |
| 2. JS challenge without a runtime | 61 formats with the provider in all 9 provider launches, against 53 without; the 61 format ids are identical to deno's on the Mac; the provider logged "Solving JS challenges using javascriptcore" with the solver scripts v0.8.0 | Pass |
| 3. Download and mux without ffmpeg | Format 135 (H.264 Main, 854x480, 28,207,144 bytes) and 258 (AAC LC 5.1, 30,767,611 bytes) downloaded at their exact expected sizes over 4 connections with 0 retries; muxed file 58,939,168 bytes, 634.567 s against yt-dlp's 635 s, `AVPlayer` `readyToPlay`, and 2.92 to 3.04 s played after 3 s | Pass with the DASH fixup; without it the muxed file reads 1269.133 s, a fail |

The no-fixup failure is reproducible: both no-fixup launches that downloaded produced 1269.133 s, and on the Mac AVFoundation reads the unmodified downloads as 1269.133 s and 1269.204 s while ffprobe reads 634.567 s and 634.624 s.
The cause is the init segment: `mvhd`, `tkhd` and `mdhd` declare 9,746,944 / 15,360 = 634.57 s (video) over an empty sample table, and the fragments add another 634.57 s; zeroing those fields gives 634.567 s and 634.580 s, while hiding `sidx` or `edts` changes nothing.
ffprobe and AVFoundation on the Mac agree on the fixed file: 19,037 video frames over 634.567 s and 29,748 audio frames over 634.580 s.

Timings, from `launches.csv`:

| Measure | Value |
|---|---|
| Python start (`Py_InitializeFromConfig` and `sys.path`) | 0.027 to 1.007 s |
| `import yt_dlp`, first launch on a fresh simulator (no bytecode cache) | 7.67 s; 25.05 s while a device build ran on the same Mac |
| `import yt_dlp`, later launches (cache in `Library/Caches`) | 0.35 to 1.86 s in 7 launches; 7.72 s once, while a UI test ran on another simulator |
| Extraction with the provider | 3.85 to 7.11 s in 7 launches; 30.3 and 30.7 s in 2 |
| Extraction without a provider | 11.55 s (1 launch) |
| Download of both streams, 56.2 MiB | 5.7 to 22.8 s per stream |
| Passthrough mux | 1.94 to 24.38 s |

App size added, measured on an unsigned Release build for `iphoneos` arm64 (`data/0005/app-size.txt`):

| Part | On disk |
|---|---|
| CPython standard library | 53,952 KiB, of which `test` is 37,652 KiB |
| yt-dlp, yt-dlp-ejs, certifi | 13,024 KiB |
| `Python.framework` and 67 extension-module frameworks | 25,212 KiB |
| Total added | 92,188 KiB on disk; about 25.9 MB zipped (27,673,791 bytes for the app, less 1,730,601 for the executable alone) |
| Total added with `test`, `idlelib`, `ensurepip`, `tkinter` and `turtledemo` removed | about 50,300 KiB on disk; about 14.8 MB zipped |

## Consequences

- 2 of the 8 provider launches that tried to download got HTTP 403 on the first stream request; both, and only those, were served the `player_es6_tcl` player, which yt-dlp 2026.10.26 does not recognise ("Unable to determine player JS variant", then it forces the "main" player). No yt-dlp build up to the 2026-11-17 nightly mentions `tcl`. On the Mac, 6 deno and 6 JavaScriptCore extractions were never served that variant and every stream URL answered 206, so whether deno also gets 403 on that variant is not known. Proposed for Phase 4b, untested: re-extract and retry once on a 403 at the start of a download.
- `ferry_jsc.py` depends on yt-dlp's private `EJSBaseJCP`, so yt-dlp stays pinned exactly and an upgrade should pass `spikes/ytdlp/tools/run-sim.sh` before it lands.
- Stream URLs expire and are bound to the extraction, as Phase 4b already assumes; the downloads used yt-dlp's `http_headers`, including its User-Agent, through `SegmentedDownload`'s `userAgent` and `httpAdditionalHeaders`.
- The bytecode cache must live in a writable folder (`pycache_prefix`), since the bundle is read-only; it cut `import yt_dlp` from 7.67 s on a fresh simulator to under 2 s in 7 of 8 later launches.
- Python runs on its own thread with a 16 MiB stack; no stack overflow was seen, but the default 512 KiB was never tried.
- Pruning the standard library is worth about 11 MB of the download and is left to Phase 4b.
- Not measured: the device row; the solver's speed on a phone, where JavaScriptCore is expected to run without its JIT; memory use; and playback in Files.app, which needs the device.

## Confirmation

On the simulator, `spikes/ytdlp/build.sh simulator` then `OUT=<dir> spikes/ytdlp/tools/run-sim.sh` reproduces rows 1 to 3, and `tools/compare_formats.py` compares the two format lists.
On the iPhone 13, run the app from `spikes/ytdlp/YTSpike.xcodeproj` with `-mode none -exit YES`, then `-mode jsc -mux YES -exit YES`, as the spike README says; the rows pass on the device when the provider run lists 61 formats, `mux.json` shows a duration within 1 s of 635 and `readyToPlay`, and `muxed.mp4` plays in Files.app.
If the device fails a row, the kill rule moves media links to Phase 6's remote mode, recorded in a new decision.
