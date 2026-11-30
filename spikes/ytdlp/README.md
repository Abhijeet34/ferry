# YTSpike: yt-dlp inside an iOS app

Phase 0b spike behind [decision 0005](../../docs/decisions/0005-media-links.md).
It answers three questions on the iOS Simulator:

1. Does yt-dlp run in-process inside an embedded CPython, with no subprocess?
1. Can YouTube's JavaScript challenge be solved in-process through JavaScriptCore, with no deno or node?
1. Can Ferry's HTTP engine fetch the chosen video and audio streams, and AVFoundation mux them without ffmpeg?

## How it works

| Piece | What it does |
|---|---|
| `YTSpike/PythonHost.c` | Starts an isolated CPython from `Python.xcframework` with the bundle's `python`, `app` and `app_packages` folders, and runs code on the calling thread |
| `python/ferry_probe.py` | Runs `yt_dlp.YoutubeDL.extract_info` with no external JS runtime and writes metadata, the format list and the two chosen formats as JSON |
| `python/ferry_jsc.py` | A yt-dlp JS challenge provider: subclasses yt-dlp's `EJSBaseJCP` and evaluates the EJS solver script in a `JSGlobalContext` through JavaScriptCore's C API, loaded with `ctypes` |
| `YTSpike/Spike.swift` | Runs the probe on a thread with a 16 MiB stack, downloads the chosen streams with FerryKit's `SegmentedDownload`, muxes them with `AVMutableComposition` and an `AVAssetExportSession` passthrough export, then loads the result in `AVPlayer` |
| `YTSpike/DashFixup.swift` | Zeroes the durations a YouTube DASH file's `moov` declares, which AVFoundation otherwise counts twice |
| `tools/run-sim.sh` | Installs the app on a fresh simulator and runs four launches: no provider; JavaScriptCore with download and mux, without and with the fixup; JavaScriptCore again with a warm bytecode cache |
| `tools/compare_formats.py` | Compares format lists from probe results or `yt-dlp -j` output |

Launch arguments: `-mode none|jsc`, `-url <page>`, `-mux YES`, `-fixup NO`, `-exit YES`.
Each launch writes `<mode>.json`, `host-<mode>.json` and, with `-mux`, `mux.json` and `muxed.mp4` to the app's Documents folder.

## Run it

```bash
./build.sh simulator
OUT=$TMPDIR/ytdlp-run tools/run-sim.sh
python3 tools/compare_formats.py jsc=$TMPDIR/ytdlp-run/jsc/jsc.json none=$TMPDIR/ytdlp-run/none/none.json
./build.sh device   # unsigned Release build for iphoneos, to measure size
```

Both scripts run outside the agent sandbox: SwiftPM resolves FerryKit's dependencies, `simctl` needs CoreSimulator, and the app reaches YouTube.
Outside the sandbox `$TMPDIR` is a different folder; set `FERRY_YTDLP_WORK` to the same path for both scripts if they run in different shells.
`run-sim.sh` creates an iPhone 17 simulator on the iOS 27.2 runtime and deletes it afterwards; set `SIM=<udid>` to reuse one.

For the device row, open `YTSpike.xcodeproj` after `./build.sh simulator` (which creates the two symlinks it reads), pick the phone and run with the same launch arguments from the scheme editor.
The muxed file is in the app's Documents folder, which Files.app shows under On My iPhone, YT Spike.

## Pinned dependencies

| Dependency | Version | Licence | SHA-256 of the archive |
|---|---|---|---|
| [Python-Apple-support](https://github.com/beeware/Python-Apple-support/releases/tag/3.14-b14) (CPython 3.14.10 for iOS; OpenSSL 3.5.9, libFFI 3.4.7, BZip2, XZ, mpdecimal, Zstandard) | `3.14-b14`, published 2026-10-26 | BSD-3-Clause (the build tooling); CPython is PSF-2.0; OpenSSL Apache-2.0 | `703ff822529f46edcbcd8b88096b2544f6990f3109ad38b4b4b61bb489a7c1ee` |
| [yt-dlp](https://pypi.org/project/yt-dlp/2026.10.26/) | `2026.10.26`, published 2026-10-26 | Unlicense | `a05c5b5d8562f7e8a62f5334348b406af4930d56d3a65f8021d14af0e22339ae` |
| [yt-dlp-ejs](https://pypi.org/project/yt-dlp-ejs/0.8.0/) (the challenge solver scripts; the version yt-dlp 2026.10.26 pins) | `0.8.0`, published 2026-03-17 | Unlicense AND MIT AND ISC | `79300e5fca7f937a1eeede11f0456862c1b41107ce1d726871e0207424f4bdb4` |
| [certifi](https://pypi.org/project/certifi/2026.10.23/) (CA bundle; yt-dlp's `pin` extra version) | `2026.10.23`, published 2026-10-23 | MPL-2.0 | `e9b54de76e530bb6cf0ccd036787103acb58fd42ba930ea8bf948ddbaa2f61d1` |

Every hash matched the digest PyPI or GitHub publishes for the file; `build.sh` refuses an archive that does not match.
3.14 is the newest CPython line yt-dlp 2026.10.26 declares support for.

## Known limits

- `ferry_jsc.py` subclasses `EJSBaseJCP` from `yt_dlp.extractor.youtube.jsc._builtin`, which yt-dlp's EJS wiki calls private; a yt-dlp upgrade can break it, and the spike pins the version for that reason.
- On a phone, JavaScriptCore in a third-party app is expected to run without its JIT, so the solver may be slower there than on the simulator; not yet measured.
- The Install Python build phase copies the whole standard library; nothing is pruned.
