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

1. Repository through `repo-standard new`, Xcode project, `FerryKit` package, CI running `swift test` and an iOS build.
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
1. Long lists: a composite index on `(state, finishedAt DESC, id DESC)`; Finished loads in keyset pages of 100 and observes only the loaded window; Queue loads whole, since the scheduler bounds it.
1. Search: an FTS5 external-content table over name and host, kept in step by triggers, prefix-matching as the owner types; the result set is observed like any list, so a downloading result shows live progress and the same ferry line as the Queue.
1. Lists are inset-grouped cards, one per section, and every count names its unit ("4 files, 4.9 GB").
1. Long content never becomes one long scroll: on the Queue, Needs attention and Up next show two rows and then Show all, which opens that section alone, paged; Finished folds older days; a torrent's file list and tracker list open as their own screens.
1. Search opens on a list of six filters (Downloading, Paused, Needs attention, Seeding, Finished today, Torrents), each with its live count and each a query on a stored state, so the filter is exact; empty filters are hidden; a chosen filter becomes a search token in the field. No results uses the system `ContentUnavailableView.search` wording.
1. Finished jumps through history by dragging the system scroll indicator, with the sticky month header naming where you are; tapping the header opens a month list. No custom index.
1. Seeding uses the same line as downloading, mirrored and green, and the seeding detail keeps the downloading detail's rows in the same order. Its figure is megabytes sent back, never a ratio.
1. Live numbers are true and calm: amounts and percentages are exact; speed is the real bytes of the last 2 seconds; time left is "about N min" from the last 30 seconds and may rise or fall; every number on screen updates together on one 1-second beat; digits are monospaced (`.monospacedDigit()`) and swap with no rolling transition (`.contentTransition(.identity)`); the progress line animates between two real readings, never ahead of them; Reduce Motion stops the ferry rocking, never the numbers. Proof: a unit test feeds recorded byte counts and asserts the shown speed equals the last 2 seconds' bytes and that all values change on the same tick.
1. Checksum safety: SHA-256 is computed over the contiguous prefix while downloading, so only the tail is hashed after the last byte; until it matches, the file stays in a private folder under Application Support, invisible to Files and other apps; Open and Share are replaced by the check's progress; on a match the file is moved atomically into the Ferry folder; on a mismatch it stays private with Download again, Remove, and Keep anyway behind a confirmation. Proof: an integration test serves a corrupted file and asserts it never appears in the Ferry folder; a test times the post-download check for a 6 GB file on the device.
1. Floating glass keeps what is behind it unreadable: the system scroll-edge effect under the tab bar and top buttons, and Reduce Transparency makes them solid. Check: a screenshot test with text scrolled under the tab bar.
1. One large figure, only where progress is the screen's job: the download detail's percentage and the amount sent while seeding. The Queue shows a full-width ferry line for the whole queue under its title, with the rate in ink in the line beneath; a finished file leads with Open and Share under its name, size in the line above. Faults carry no box: a red headline with the warning glyph, plain text, and the way out as a tonal key, since bold ink text did not read as a control (`FaultText` in `App/Design.swift`). Approved as Harbour v22.
1. A row's trailing glyph comes from the system control, never drawn by hand: `NavigationLink` (›) only for a screen inside Ferry; `Picker` with `.menu` style (⌃⌄) for a choice made in place; `Link` or `openURL` with `arrow.up.forward` (↗) for Files and iOS Settings; nothing for a fixed value, a `TextField` (Save as) or an in-place action (search filters). When a choice has only one valid value, such as Start when the file does not fit, the row shows it as fixed text. Long sections shorten one way only: the first two rows, then Show all, when there are more than three. Proof: an XCUITest walks every Settings and add-sheet row and checks each one's accessibility traits (button, adjustable, link) against this table.
1. Content keys are flat in the system prominent style and cards carry a hairline only; shadows belong to the floating glass layer.
1. Remaining states drawn in Harbour v17 and built in Phase 3a: Select in Finished, the press-and-hold menu, the Remove confirmation and 5-second Undo, not enough space before download (Phase 3b builds the waiting), start later (Phase 3b), a video link (Phase 4b), already downloaded, Show all, notifications denied, and the largest text size. The Share extension compact sheet is built in Phase 5.
1. Select in the Queue, added 2026-11-30 because acting on several downloads took a swipe each: the Finished fold's pattern, with Select all, Done, and a bar in the tab bar's place holding Pause, Resume, the picked count and size, and Remove. Each key acts only on the picks it can change and names how many; a checksum mismatch keeps its own choice. Every row shows while picking, so Select all hides nothing behind Show all. Resume puts the picks back in line rather than running each at once, which would push the others out of their slots. Proof: `testQueueSelectPausesResumesAndRemovesSeveral`; the engine's bulk halt never starts a pick in a slot another pick freed (`haltingSeveralNeverStartsOneOfThemInAFreedSlot`).
1. Legibility: SF Pro's high-legibility stylistic set (`ss06`: serifed I, tailed l, slashed zero) on all app text through `UIFontDescriptor` feature settings, since I and l are otherwise the same shape in file names; large figures tracked no tighter than -2%; times follow the 12- or 24-hour setting via `Date.FormatStyle`; nothing below 13 points. Proof: a snapshot test renders "Il1 0O" in each text style and checks it against a reference image.
1. No hardcoded device or version text: About reads `UIDevice.current.localizedModel` and `CFBundleShortVersionString` with `CFBundleVersion`.
1. Type follows Dynamic Type styles: row names Body, detail names Title 2, summaries Subheadline, meta Footnote; the large figures scale with `@ScaledMetric` and are capped so the largest text size still fits.
1. Glass only on the floating layer (top buttons, tab bar, search), through the system `glassEffect`, never hand-made; content keys use the system prominent button style; the selected tab is the system capsule.
1. Foldable iPhone: one column below 600 points wide, list and detail above it; folding keeps the selection, scroll position, open sheet and search text. Checked on the iPhone Duo simulator, whose screens are 466 by 678 and 669 by 951 points.
1. iPad: one large figure per screen; the list column states its rate in a line.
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

Parallel-download limit, per-task and global speed limits, Wi-Fi-only and cellular policy, Pause in Low Power Mode, priorities, and the opt-in keep-alive decided in [0002](docs/decisions/0002-background-execution.md), which is not built yet.

The keep-alive moved to Phase 4 on 2026-11-19: Stop on iOS's banner and iOS taking its time back reach Ferry as one event, and Ferry now pauses on it (addendum to [0002](docs/decisions/0002-background-execution.md)), so the keep-alive's web trigger, "after a `BGContinuedProcessingTask` expired with work left", no longer occurs; torrents remain its use.

The keep-alive, named "Keep going when iOS would stop" in Settings:

1. Add `audio` to `UIBackgroundModes` beside `processing`.
1. Play a looped silent buffer through an `AVAudioSession` in `.playback` with `.mixWithOthers`, so other apps' sound is untouched.
1. Run it only while the setting is on and Ferry is in the background with a torrent active or seeding, or after a `BGContinuedProcessingTask` expired with work left; stop it the moment the queue is idle.
1. On an audio interruption (a call), let the downloads fall back to the continued task, and restart the silence when the interruption ends.

Start, a row in the add sheet with Now, Tonight after 01:00, When there is room, and Choose a time:

1. Built as two columns on a queued download (migration v7), not two new states: `startAfter` and `waitsForRoom`, read by one rule, `DownloadRecord.startAllowed`, which the engine, the rows and the background request share. The queue already held rows by time for retries, so a state would have duplicated that. The engine never starts either early, and wakes itself at the time.
1. Web downloads use `URLSessionTask.earliestBeginDate` on the background session, so iOS starts them at that time or later even with Ferry closed; the copy says "after", never "at". When Ferry is open at the time, the segmented engine takes over. Built 2026-11-19: on leaving Ferry each scheduled download is prepared (file at full size, an empty checkpoint) and lent to the session, which the engine then leaves alone; on return Ferry takes it back. Proven on the iPhone 13: set for 20:04:01, the first range request reached the server at 20:04:07 with the phone locked. With a speed limit set nothing is lent, since the session cannot be held to it and Settings says every download shares the limit; the download starts when Ferry next runs after its time.
1. Torrents can be scheduled only while the keep-alive is on, since iOS closes peer connections while Ferry is suspended; otherwise the option is unavailable with that reason.
1. Free space is read from `volumeAvailableCapacityForImportantUsage` when a download is added, on launch, on each background wake, and after a removal in Ferry. A download that does not fit is offered When there is room instead of a disabled key, and starts on its own when it fits, posting a notification if Ferry is in the background.

Links open in the default browser through `UIApplication.open`, and the copy says "your browser": iOS has no API that names the default browser (`UIApplication.isDefault(_:)`, iOS 18.2, reports only on the calling app).

Proof: tests against the local range server for each limit; a test that a scheduled task does not begin before its date and that a too-large download moves from waiting to active once space is freed; a frame-rate trace with 10 active tasks (measured 2026-11-19 on the iPhone 13, `testScrollingTheQueueWithTenDownloadsRunning`: hitch time 2.4 ms per second, 0.2 hitches per scroll, 57 fps, the once-a-second beat 13 ms); an unplugged on-device run of the keep-alive that logs battery level at start and end, which 0003 did not record.

### Settings: what each one does and how it is proven

A setting ships only with its feature and a test that flips it and checks the behaviour; a switch that changes nothing is a defect.
"Connections each" was dropped on 2026-11-18: the engine chooses it, starting at 8, backing off on 429, 503 or resets, regrowing when the server keeps up, capped at 16.

| Setting | Control | Mechanism | Proof | Phase |
|---|---|---|---|---|
| Downloads at once | Stepper, 1 to 10 | Scheduler active limit | Local server: with 2, a third task stays queued until one finishes | 3b |
| Speed limit | Picker | Token bucket in the engine's read loop; libtorrent's rate limit for torrents. A background `URLSession` handoff cannot be throttled, and the setting says so | Local server measures the rate within 10 percent | 3b, 4 |
| Use cellular data | Switch | `allowsCellularAccess` on every session; torrents pause on cellular | Network Link Conditioner on the device | 3b |
| Pause in Low Power Mode | Switch | `ProcessInfo.isLowPowerModeEnabled` and its change notification | Toggle Low Power Mode on the device mid-download | 3b |
| Keep going when iOS would stop | Switch, off | Silent-audio keep-alive above | Unplugged run with battery logged | 3b |
| When you remove a download | Picker: Ask, Keep file, Delete file | Remove asks or follows the choice; Undo for 5 s | XCUITest for each choice | 3a |
| Share after downloading | Picker: Off, Until it has sent its size, Until it has sent twice its size, Until you stop it | `TorrentEngine` compares data sent to the size each beat and stops at the goal, kept in the row (v10), since libtorrent's share limit is session-wide | `aFinishedTorrentIsSharedUntilItHasSentItsSize`: a second client fed only by Ferry, stopped at 1.0 | 4 |
| Share on cellular | Switch, off | Sharing waits on cellular, the goal kept | `sharingWaitsWhileItIsNotAllowed`; device run | 4 |
| Extra trackers | Screen with a switch | Daily fetch merged as a lower tier | Test with a local list server | 4 |
| When a download finishes, When one needs attention | Switch | Ferry does not post that kind; greyed with a link to iOS Settings when notifications are denied | Unit test of the posting rules, device check | 5 |
| Progress on the Lock Screen | Switch | No Live Activity is started; iOS's own Live Activities switch also wins | Device check | 5 |

## Phase 4: torrent engine

libtorrent XCFramework, Swift actor wrapper, magnet and `.torrent` add flow with file picker, resume data, tracker handling and seeding.
The spike in `spikes/libtorrent` sets only listen interfaces, DHT, LSD, UPnP and NAT-PMP, and error alerts; everything below is new work.

1. Trackers: keep each torrent's own tiers; merge an extra list, fetched at most daily and cached in the app group, as a lower tier; record each tracker's last result and next announce for the Trackers screen.
1. OpenSSL in the XCFramework, so the HTTPS trackers that most of an extra list is made of work ([0001](docs/decisions/0001-phase-0-engines.md)).
1. Resume data saved on every `save_resume_data_alert`, on pause and on backgrounding, written atomically to the app group, so a kill never forces a full recheck.
1. Seeding: stop once the amount sent back reaches the chosen goal (its size, twice its size, or never); Wi-Fi only unless allowed; in the background only with the keep-alive on, since iOS closes peer sockets on suspend.
1. Choosing files: a large sheet when a torrent has more than 20 files, with folders that fold, a part-chosen state, Select all, and a filter; the selection is applied through libtorrent file priorities.
1. Adding a torrent, three ways in, one sheet:
   - Magnet: `magnet:` is declared in `CFBundleURLTypes` and handled by `.onOpenURL` (and by the Share extension and paste). `lt::parse_magnet_uri` validates it (v1 `btih`, v2 `btmh`, hybrid); a bad hash is refused in words. The `dn` name shows at once, and the file list is fetched from peers with progress ("4 peers so far"). Add to queue works before the list arrives: every file is chosen and the list keeps being fetched in the background. The metadata is saved so it is never fetched twice.
   - `.torrent` file: `org.bittorrent.torrent` is declared in `UTImportedTypeDeclarations` (extension `torrent`, MIME `application/x-bittorrent`) with a `CFBundleDocumentTypes` entry, so Open in Ferry appears for a browser download or a file in Files. Ferry copies the file in (security-scoped access when it is opened in place) and parses it with `lt::torrent_info`.
   - Web link to a `.torrent`, pasted or shared: Ferry fetches it itself when the URL ends in `.torrent` or the response is `application/x-bittorrent`, capped at 10 MB, and goes straight to the file list. A tapped web link stays with the browser, since iOS gives `https` links to apps only through universal links on domains the app owns.
   - All three land on the same add sheet with the file list; the same info hash already in the Queue or Finished shows Already downloaded.
1. Network changes: rebind listen sockets when the interface changes (Wi-Fi to cellular), and pause torrents on cellular unless allowed.
1. Local network: LSD multicast and UPnP or NAT-PMP trigger the Local Network permission; ask in context and show "Off, allow in Settings" when refused.

The torrent detail shows peers, trackers working, files chosen and data sent; the piece map is dropped, matching the design.

Proof: a local tracker plus seeder on this Mac serves a torrent the device completes with a SHA-256 match, then resumes after an app kill without a full recheck; `xcrun simctl openurl` with a magnet and opening a `.torrent` from Files both land on the file list; unit tests parse v1, v2 and hybrid magnets, a magnet with no name, a bad hash, and a corrupted `.torrent`; it then seeds to a second client until ratio 1.0 and stops; a dead tracker in the list shows as not answering while the others work.

Slices, each shipped through `scripts/check.sh` with its own tests:

1. Done 2026-11-30: `scripts/build-libtorrent.sh` builds libtorrent 2.0.15 and Boost 1.92.0 from SHA-256-pinned releases, with the shim, into `FerryKit/Vendor/FerryLT.xcframework` (not committed; about 3 minutes); the `FerryTorrent` product holds the session, so the Share extension never links libtorrent.
1. Done 2026-11-30: `TorrentEngine` runs a queued magnet through one session into the downloads folder, with a numbered name on a clash, pause keeping what arrived, and magnet checking without a session. Proof: `TorrentEngineTests`, a loopback seeder found only through the magnet's `x.pe` hint, SHA-256 match.
1. Done 2026-11-30: the app runs both engines; a magnet in the Add sheet is checked and named, its row counts peers, and Pause, Resume and Remove reach it; the v9 migration adds info hash, peers and data sent. Proof: `testAMagnetLinkDownloadsFromPeersAndFinishes` against `ferry-seed`, a seeder `scripts/uitest.sh` runs on the Mac, and `testABadMagnetLinkIsRefusedInWords`.
1. Done 2026-11-30: torrents keep to Downloads at once (web downloads take slots first), the save folder and a share of the speed limit; `.torrent` files open from a web link (by extension or `application/x-bittorrent`, capped at 10 MB) and from Files or a browser's download, kept by info hash so the file list is never fetched from peers; the same info hash already in Ferry is named in Add. Proof: `TorrentEngineTests` and `testALinkToATorrentFileOpensAsTheTorrent`.
1. Done 2026-11-30: OpenSSL 3.5.9 built into libtorrent for HTTPS trackers, their certificates unchecked since iOS gives OpenSSL no roots ([0004](docs/decisions/0004-openssl-for-trackers.md)); resume data saved on stop, every 30 s and on leaving the screen. Proof: `aPausedTorrentResumesInANewSessionWithoutACheck` zeroes the partial file after a pause and still counts its bytes.
1. Done 2026-11-30: choosing files, in Add and in the detail, as libtorrent file priorities kept beside the resume data. Proof: `onlyTheChosenFilesAreFetchedAndPlaced`, `testATorrentsFilesAreChosenBeforeItDownloads`.
1. Done 2026-11-30: sharing after downloading, to a goal kept in the row (v10), from where the files were placed, waiting on cellular unless allowed. Proof: `aFinishedTorrentIsSharedUntilItHasSentItsSize`, a second client fed only by Ferry, stopped at 1.0; `testAFinishedTorrentIsSharedUntilStopped`.
1. Done 2026-11-30: the extra tracker list, fetched at most daily, and each tracker's last answer in the detail. Proof: `anExtraTrackerThatNeverAnswersShowsAsNotAnswering`, `testATrackerThatNeverAnswersShowsAsNotAnswering`.
1. Done 2026-11-30: torrents wait with the queue's hold (cellular off, no connection, Low Power Mode), and the session reopens its sockets when the network changes. Proof: `aTorrentWaitsWhileTheQueueHolds`, `testATorrentWaitsForWiFiWithCellularOff`.
1. Done 2026-11-30: LSD, UPnP and NAT-PMP start with the first torrent, so iOS asks for Local Network access there; a refusal is named in Settings. Proof: `localDiscoveryWaitsToBeTurnedOn`, `testRefusedLocalNetworkAccessIsNamedInSettings`.
1. Built 2026-11-30, device proof pending: the keep-alive, "Keep going when iOS would stop" in Settings' Torrents section, as set out in Phase 3b above, for torrents only. It plays while Ferry is off screen and a torrent runs, waits to run or shares, holds the store open meanwhile, starts again after a call, and logs the battery level each minute. Proof so far: `testATorrentKeepsGoingInTheBackgroundWithKeepGoingOn` moved 0.5 MB in 30 s away with the switch off and passes with it on (iPhone 17 simulator). On the iPhone 13, locked and unplugged, a 3.4 GB torrent finished in the background and the keep-alive stopped with it (addendum to [0002](docs/decisions/0002-background-execution.md)). Still owed: its battery cost, from an hour's run that starts below 90 percent.
1. Done 2026-12-01: with the keep-alive off, torrents step back into the queue with their resume data when Ferry leaves the screen, and carry on on return; before, they ran into a suspended store. Proof: `torrentsStepAsideWhileFerryIsAwayAndCarryOnAfter`, `sharingStopsWhileFerryIsAway`, `testATorrentCarriesOnAfterFerryWasAway`.
1. Done 2026-12-01: Add chooses a torrent's sharing and, with the keep-alive on, its start time; a magnet's file list is fetched from peers in Add with a count of peers, kept as a .torrent, and a download started mid-fetch takes over from it. Proof: `theChoiceInAddWinsOverSettingsWhenATorrentFinishes`, `aScheduledTorrentStartsAtItsTimeAndNotBefore`, `aMagnetsFileListIsFetchedWithoutDownloadingIt`, `aDownloadStartedMidFetchIsNotTakenByTheFetchEnding`, `testSharingChosenInAddSharesThatTorrent`, `testATorrentStartsLaterOnlyWithKeepGoingOn`, `testAMagnetsFilesAreChosenInAddOnceItsListArrives`, `testAMagnetAndATorrentFileOpenedFromOutsideArriveInAdd`, `v2AndHybridMagnetsAreCheckedAndKnownByOneHash`.
1. Not yet: the device proofs above (a kill and resume on the phone, a second client on the network), and the keep-alive's battery cost.

## Phase 4b: media links

Paste or share a page link (YouTube and the other sites yt-dlp supports) and download the media through the Phase 0b route.
The add sheet shows title, length and a short list of formats instead of a file size; extraction runs again before any resume, because stream links expire.

Proof: three sites from yt-dlp's supported list complete on the device with a playable file, and one is resumed after an app kill.

The route is decision [0005](docs/decisions/0005-media-links.md), the Phase 0b spike.

1. Done 2026-12-01: a page link in Add is read by yt-dlp 2026.11.23 in Ferry's own CPython 3.14 (`scripts/build-python.sh` fetches both, pinned by SHA-256), with the spike's JavaScriptCore challenge provider. Add shows the title, the site, the length and a Format: up to three H.264 MP4 heights to 1080p, then Audio only, stereo before surround. A live stream, a playlist and a video with no format iPhone plays each say so; a page with no video still says it is a page. The standard library's `test`, `idlelib`, `ensurepip`, `tkinter` and `turtledemo` are left out; the Release app is 23.3 MB zipped. Proof: `Python/test_ferry_media.py` (6 tests on the Mac's CPython 3.14, one a real yt-dlp read of a local page), `testAVideoPageShowsItsTitleAndFormatsInAdd`, `testAPageWithoutAVideoSaysItIsNotAFile`.
1. Done 2026-12-01: Download fetches the chosen format. A media link is its own kind in the store; before every run the web engine asks yt-dlp for fresh stream links, fetches video then audio with the engine's resume, asks again once on a 403, and joins them with AVFoundation after zeroing the durations YouTube's DASH files declare (decision 0005). A resume skips a stream already whole; Download again and Paste a new link forget the streams. The file is named for the page's title. Proof: `MediaJoinTests` and `MediaDownloadTests` (8 tests on DASH-shaped fixtures from `FerryKit/Tests/FerryKitTests/Fixtures/dash/make.sh`), `testAVideoPageShowsItsFormatsAndDownloadsIntoFinished`; run against YouTube on the iPhone 17 simulator, the Blender Foundation's Big Buck Bunny (`aqz-KE-bpKQ`) arrived as 1920x1080 H.264 with stereo AAC, 634.58 s, 267,823,162 bytes, in 58 s of fetching.
1. Done 2026-12-01: a page shared from another app queues as a media link, since the share extension has no room for Ferry's Python; the engine names it for the page's title when it starts, and a page with no video waits under Needs attention as "No video found". Share also queues a magnet link, which it had still called unsupported since Phase 4, and sends a .torrent link to Add. A title's slashes and colons stay in its file name ("AC/DC: Live" is "AC-DC - Live"); the server-name rule had kept only what followed the last slash. Proof: `aSharedPageIsNamedForItsTitle`, `aTitleKeepsWhatASlashOrColonWouldCut`, `testSharingAVideoPageQueuesItsVideo`.
1. Not yet: the device proof (three sites on the iPhone 13 with a playable file, one resumed after a kill), and the solver's speed on a phone, where JavaScriptCore runs without its JIT.

## Phase 5: system surfaces

Live Activity and Dynamic Island, notifications, Share extension, App Intents and Shortcuts, Control Center control, `ferry://` and `magnet:` handling, Files.app visibility.

Notifications: permission asked after the first download starts; finished files notify passively and group into one thread; failures notify actively with Retry, Paste new link and Remove; nothing notifies while Ferry is in front; a delivered notification is removed when its file is opened or removed.
Each download posts under one identifier, its id, so a later state replaces the earlier notification instead of adding another.
One Live Activity for the whole queue, with Pause and Resume through an App Intent; its ferry shows the real state: sailing while bytes move, grey and still when paused, docked when done, ending with a summary that stays 15 minutes.

Proof: each entry point adds a task end to end on a device, recorded as a screen capture; each of the two notification switches turns its notifications off.

## Phase 6: remote mode

aria2 JSON-RPC client, remote list and add (URL, torrent file, magnet), Keychain-held secret, connection health.

Proof: drives a local `aria2c --enable-rpc` on this Mac through add, pause, remove.

## Phase 7: install on the owner's devices

Signed build on iPhone and iPad through Xcode or internal TestFlight, a one-page install and re-sign note in `docs/`.

Proof: the build runs a 30-minute mixed HTTP and torrent session on each device.

## Out of scope for this plan

Everything listed under non-goals in the spec; any of it returns as a new proposal, not a mid-phase addition.
