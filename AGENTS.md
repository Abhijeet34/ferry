# ferry

A personal-use iOS download manager; never an App Store build, so on-device BitTorrent and the silent-audio keep-alive are allowed.
`docs/spec/download-manager.md` owns the goals and design, `PLAN.md` the phases, and `docs/decisions/` every measured choice with its raw data.

## Build

```bash
scripts/build-libtorrent.sh   # once per clone: FerryKit/Vendor/FerryLT.xcframework, not committed
scripts/build-python.sh       # once per clone: Vendor/python, CPython for iOS and yt-dlp, not committed
cd FerryKit && swift build
xcodebuild -project Ferry.xcodeproj -scheme Ferry -destination 'id=<udid>' -allowProvisioningUpdates build
```

Both need to run outside the agent sandbox:
- SwiftPM's manifest sandbox cannot nest inside Seatbelt (`sandbox_apply: Operation not permitted`). Use `--disable-sandbox` for SwiftPM if you must stay sandboxed.
- Fetching a dependency clones into `.build/checkouts`, whose `.git/config` the sandbox refuses.

## Test

`scripts/check.sh` is the gate every change passes before it is committed, about 4 min: the engine tests, an unsigned iOS build of the app, `repo-standard check`, the docs shape rule, Markdown, a secret scan, zizmor and shellcheck; `--fast` skips the iOS build.
It replaces macOS CI, which the owner turned down on cost; GitHub Actions runs the dependency-advisory caller and `ci.yml`, whose `checks` reruns the shellcheck and the full-history secret scan on Linux.
`cd FerryKit && swift test` alone runs the engine, store and torrent tests, 170 tests in about 3 min.
`python3.14 -I Python/test_ferry_media.py` runs the media-link tests on the Mac's CPython 3.14, the version Ferry embeds, in seconds.
`scripts/uitest.sh [simulator]` runs the 77 UI tests (5 skip on a simulator: 3 device measurements, the design tour, and one for a screen that turns to two columns) against `scripts/test-server.py` in about 30 min, and exports each screen's screenshot; run it outside the sandbox.
On a simulator it grants Ferry Paste from Other Apps in the simulator's TCC store, and builds libtorrent first if a clone lacks it.
`TEST_RUNNER_FERRY_TOUR=1` adds a screen tour in light and dark for design review (`UITests/FerryTourTests.swift`).
Runs share one build cache, `$TMPDIR/ferry-uitest-derived` (`UITEST_DERIVED` overrides it); a run's own folder holds only its results and screenshots.
Run it outside the agent sandbox: inside it, `NSFileCoordinator` fails with Cocoa error 512 and `aSecondProcessSeesWritesThroughTheSharedFile` fails, measured 2026-11-17.
`FERRY_BENCH=1 swift test -c release --filter benchmark` adds a 1 GiB loopback benchmark.
Device behaviour (background, locked) is proved with `spikes/bgthroughput/`, not unit tests; its README has the steps.

## Rules a change is held to

- Never edit a GRDB migration that has run on a device; add a new one. `Store.migrator` is append-only, and `everyOlderSchemaMigratesForwardKeepingItsRows` replays each prefix.
- `Store.add(url:)` is the trust boundary for links from Share, deep links and the clipboard: only `http(s)` with a host and `magnet`. Widening it is a security change.
- Every new dependency is pinned exactly to a release at least 7 days old (`FerryKit/Package.swift` shows the form).
- The background strategy is decided in `docs/decisions/0002-background-execution.md`; change it only with a new measured decision record.
- The app group is `group.com.halderworks.ferry` and the store is `Library/Application Support/ferry.sqlite` inside it; the container root is outside what `devicectl` can read.
