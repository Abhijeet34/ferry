import BackgroundTasks
import FerryKit
import FerryTorrent
import GRDB
import Foundation
import Network
import Synchronization
import UIKit

/// Keeps the download queue moving when the owner leaves the app, the way decision 0002
/// measured: the engine runs under a `BGContinuedProcessingTask`, and when that expires the
/// running download's remaining ranges go to a background `URLSession` until the app returns.
@MainActor
final class BackgroundRunner {
    static let taskPrefix = "com.halderworks.ferry.download."

    let store: Store
    let engine: DownloadEngine
    let handoff: RangeHandoff
    /// Torrents and magnet links, through one libtorrent session; nil when the session could not
    /// open, and such a download then waits in the queue.
    let torrents: TorrentEngine?
    /// Bytes free where downloads land, as the engine measures it (a test can pretend).
    let freeSpace: @Sendable () -> Int64?
    private let latest = LatestProgress()
    private let path = NWPathMonitor()
    /// Whether the device has a route; the engine holds the queue while it has none.
    /// Why the queue holds, or nil while it may run.
    private(set) var hold: QueueHold?
    var online: Bool { hold == nil }
    private var connected = true
    private var cellular = false
    private var task: BGContinuedProcessingTask?
    /// True from submit until the task finishes, so a second scene activation cannot submit twice.
    private var requested = false
    /// True while start() runs the queue; a task iOS hands over after it went idle ends at once.
    private var working = false
    /// When this run of the queue began: the task's progress counts what finished since then.
    private var runBegan = Date()
    /// The subtitle on iOS's progress banner, so it is set only when it changes.
    private var shownSubtitle = ""
    /// The banner's progress and when it last advanced; see ContinuedProgress.
    private var progress = ContinuedProgress()
    /// Bytes at the last sample, to tell work that moves from work that waits.
    private var lastDone: Int64 = 0
    /// Set from Stop until the next task, so the sampler does not overwrite "Paused".
    private var stopping = false
    /// Keeps the store open while Stop saves its pauses: the run ends the task as the engine
    /// stops, which suspended the store and refused every pause, so the downloads started
    /// again on return (iPhone 13, 2026-11-19).
    private var pausingAll = false
    /// Keeps the store open while scheduled downloads are readied for the session.
    private var lending = false
    private let storeSuspension = StoreSuspension()
    /// Finished and failed downloads, told by notification while Ferry is not in front.
    let notifier = Notifier()
    /// The silent-audio keep-alive, for torrents in the background (decision 0002).
    private lazy var keepAlive = KeepAlive { [weak self] in self?.note($0) }
    /// Whether a torrent runs, waits to run or shares, as the last beat saw it: read at once on
    /// leaving Ferry, before the store is suspended, since the next beat may come too late.
    private var torrentsBusy = false
    /// Whether the torrent engine was last told Ferry is away, and the store held open while it
    /// steps them aside, since that writes each row back to the queue.
    private var torrentsAway = false
    private var parkingTorrents = false
    /// A refused request is not asked again at once: the beat asks whenever bytes move with no
    /// task, and on a simulator, where iOS has none to give, that logged a refusal every second.
    private var continuedRefusedAt = Date.distantPast
    private var continuedUnavailable = false
    private var handedOff = false
    private var handlingSessionEvents = false
    private var measurementEnded = false
    /// Every scene activation calls start(); one pass at a time keeps them from stacking up
    /// behind the same hand-off.
    private var starting = false
    private var log: MeasurementLog?

    /// Unfinished and unverified files: inside the app, out of Files' reach and out of backups.
    static let partials: URL = {
        var url = URL.applicationSupportDirectory.appending(path: "Partial", directoryHint: .isDirectory)
        // Best effort: if the folder cannot be made here, the engine makes it when a download starts.
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }()

    init(store: Store, directory: URL) {
        self.store = store
        let latest = self.latest
        let logRelay = LogRelay()
        var options = DownloadEngine.Options()
        options.saveTarget = { SaveFolder.target() }
        options.downloadsAtOnce = { DownloadsAtOnce.value }
        // Whole until the first beat counts what runs.
        SpeedLimit.updateShares(web: 0, torrent: 0)
        options.speedLimit = { SpeedLimit.shares.withLock { $0.web } }
        // Media links' streams, read by yt-dlp in Ferry's own Python (PLAN.md Phase 4b).
        options.resolveMedia = { page, format in try await MediaProbe.streams(page, format: format) }
        // `-ferryFreeSpace N` pretends the disk has N bytes free, for the space-wait UI test.
        if let free = UserDefaults.standard.object(forKey: "ferryFreeSpace") as? Int64 ?? (UserDefaults.standard.string(forKey: "ferryFreeSpace")).flatMap(Int64.init) {
            options.freeSpace = { _ in free }
        }
        let measure = options.freeSpace
        freeSpace = { measure(directory) }
        let notifier = self.notifier
        let notice: @Sendable (DownloadRecord, NotificationRule.Kind) -> Void = { record, kind in
            Task { @MainActor in notifier.notice(record, kind) }
        }
        engine = DownloadEngine(store: store, directory: directory, partials: Self.partials, options: options, onProgress: { progress in
            latest.set(progress)
        }, onNotice: notice, onEvent: { event in
            logRelay.note(event)
        })
        let engine = self.engine
        let storeSuspension = self.storeSuspension
        handoff = RangeHandoff(store: store, partialFile: { engine.partialFile(for: $0) }, onEvent: { event in
            logRelay.note(event)
        }, delivering: { body in
            storeSuspension.delivering(body)
        })
        do {
            // Downloads at once counts both kinds; web downloads take their slots first, read
            // from the store, which the web engine marks active as each one starts.
            torrents = try TorrentEngine(store: store, directory: directory, partials: Self.partials,
                                         saveTarget: { SaveFolder.target() },
                                         freeSlots: {
                                             let web = ((try? store.unfinished()) ?? []).filter { $0.kind != .torrent && $0.state == .active }.count
                                             return DownloadsAtOnce.value - web
                                         },
                                         speedLimit: { SpeedLimit.shares.withLock { $0.torrent } },
                                         seedGoal: { Seeding.goal.ratio },
                                         seedingAllowed: { Seeding.allowedNow },
                                         extraTrackers: { ExtraTrackers.current.withLock { $0 } },
                                         onNotice: notice) { event in
                // iOS has now asked about the local network, so Settings may say what was answered.
                if event.hasPrefix("torrent-local-discovery on") { UserDefaults.standard.set(true, forKey: LocalNetwork.askedKey) }
                logRelay.note(event)
            }
        } catch {
            torrents = nil
            EventLog.shared.append("torrent-session-failed \(error)")
        }
        logRelay.runner = self
        observeAppState()
        observeNetwork()
        // The kept list at once, so the first torrents get it; a day-old one is fetched after.
        ExtraTrackers.load()
        Task { await ExtraTrackers.refresh() }
        Task { await sample() }
    }

    /// Each running download's freshest byte count, newer than the store's last checkpoint.
    func liveProgress() -> [DownloadEngine.Progress] {
        latest.get()
    }

    /// Starts the queue and, while the app is on screen, asks for continued processing time.
    func start() {
        guard !measurementEnded else { return }
        if let torrents { Task { await torrents.start() } }
        // A run is under way: the engine fills any free slot from the queue as it stands. Ignored
        // until the run ended, a link added beside one running download waited for it to finish.
        if starting {
            Task { await engine.start() }
            return
        }
        starting = true
        Task {
            defer { starting = false }
            // Asks the session, not a flag: after a relaunch this process never handed anything
            // off, yet chunks from the last one may still be running and would race the engine.
            // Transferring chunks finish first, so their bytes are kept; then the engine
            // fetches whatever is left.
            if await handoff.cancelUnstarted() > 0 {
                await handoff.idle()
            }
            // Scheduled downloads lent while Ferry was away come back, so the owner can change
            // them and Ferry starts them at their time while it is running.
            await engine.takeBack()
            handedOff = false
            working = true
            if task == nil { runBegan = Date() }
            await engine.start()
            // iOS shows the request as a "Downloading" banner, so ask only when something will
            // download: opening Ferry with nothing queued showed it anyway (owner, 2026-11-18).
            // Asked here, while Ferry is plainly in use: a request made as the owner left was
            // accepted but never run, and the download stopped (iPhone 13, 2026-11-19).
            if hasWork { submitContinuedTask() }
            await engine.idle()
            working = false
            if !handedOff { finishTask(success: true) }
        }
    }

    // MARK: - Measurement hooks (launch arguments, used by docs/how-to/measure-background-throughput.md)

    /// `-ferryReset YES` removes every download and its files first; `-ferryAdd <url>` queues a
    /// URL (`-ferryAddCount N` queues it N times); `-ferryLog YES` writes a CSV of bytes per second; `-ferryMeasureSeconds N` stops the
    /// queue after N seconds, so runs are comparable; `-ferryExpireAfter N` runs the expiry
    /// hand-off after N seconds.
    func applyLaunchArguments() {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "ferryReset") {
            reset()
        }
        // One link, or a list such as -ferryAdd '("a", "b")' to seed every state in one launch.
        let urls = defaults.stringArray(forKey: "ferryAdd") ?? defaults.string(forKey: "ferryAdd").map { [$0] } ?? []
        // `-ferryStartAfter N` schedules those links N seconds out, for the on-device run of a
        // download that starts with Ferry closed.
        let after = defaults.integer(forKey: "ferryStartAfter")
        let startAfter = after > 0 ? Date().addingTimeInterval(Double(after)) : nil
        for url in urls {
            // Several copies make a queue long enough for a 10-minute window.
            for _ in 0..<max(1, defaults.integer(forKey: "ferryAddCount")) {
                do {
                    try store.add(url: url, startAfter: startAfter)
                } catch {
                    note("add-failed \(error)")
                }
            }
        }
        // `-ferryAddLater <url>` queues one link set to start `-ferryLaterAfter` seconds out (60
        // by default) beside the others, for the Stop-withdraws-a-lent-download test.
        if let later = defaults.string(forKey: "ferryAddLater") {
            let asked = defaults.double(forKey: "ferryLaterAfter")
            let seconds = asked > 0 ? asked : 60
            do {
                try store.add(url: later, startAfter: Date().addingTimeInterval(seconds))
            } catch {
                note("add-failed \(error)")
            }
        }
        // Finished downloads spread one every few hours back in time, for long-list checks.
        let seed = defaults.integer(forKey: "ferrySeedFinished")
        if seed > 0 {
            do {
                try seedFinished(seed)
            } catch {
                note("seed-failed \(error)")
            }
        }
        // A link whose checksum cannot match, for the mismatch screens in the UI tests.
        if let url = defaults.string(forKey: "ferryAddMismatch") {
            do {
                try store.add(url: url, sha256: String(repeating: "0", count: 64))
            } catch {
                note("add-failed \(error)")
            }
        }
        if defaults.bool(forKey: "ferryLog") {
            log = try? MeasurementLog()
            note("start")
        }
        let expireAfter = defaults.double(forKey: "ferryExpireAfter")
        if expireAfter > 0 {
            // Runs the expiry path the system triggers, which cannot be forced from outside.
            Task {
                try? await Task.sleep(for: .seconds(expireAfter))
                expire()
            }
        }
        let seconds = defaults.double(forKey: "ferryMeasureSeconds")
        if seconds > 0 {
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                await engine.stop()
                if handedOff { await handoff.cancelAll() }
                measurementEnded = true
                note("end window=\(Int(seconds))")
                finishTask(success: true)
            }
        }
    }

    private func seedFinished(_ count: Int) throws {
        // From the start of today back, so each row's fold never depends on the hour: rows 0 to 3
        // are Yesterday, 4 to 32 Last week, 33 on Older.
        let today = Calendar.current.startOfDay(for: Date())
        try store.writer.write { db in
            for index in 0..<count {
                let finished = today.addingTimeInterval(-Double(index + 1) * 5 * 3600)
                let name = "Archive-\(String(format: "%05d", index)).zip"
                let size = Int64(1_000_000 + index * 7919)
                try db.execute(sql: """
                    INSERT INTO download (url, kind, state, fileName, totalBytes, receivedBytes, priority, createdAt, updatedAt, startedAt, finishedAt, attempts, host, activeSeconds)
                    VALUES (?, 'http', 'completed', ?, ?, ?, 0, ?, ?, ?, ?, 1, 'mirror.example.org', 30)
                    """, arguments: ["https://mirror.example.org/files/\(name)", name, size, size, finished, finished, finished.addingTimeInterval(-30), finished])
            }
        }
    }

    private func reset() {
        // As a fresh install: the first-run folder question comes back. Files already saved in
        // an owner's folder are theirs and stay.
        UserDefaults.standard.removeObject(forKey: SaveFolder.bookmarkKey)
        UserDefaults.standard.removeObject(forKey: SaveFolder.askedKey)
        UserDefaults.standard.removeObject(forKey: Clipboard.offeredKey)
        UserDefaults.standard.removeObject(forKey: DownloadsAtOnce.key)
        UserDefaults.standard.removeObject(forKey: SpeedLimit.key)
        UserDefaults.standard.removeObject(forKey: QueueRules.cellularKey)
        UserDefaults.standard.removeObject(forKey: QueueRules.lowPowerKey)
        // Every setting, or one a test turned on carries into the next: a kept Keep going made a
        // test that turned it on turn it off (simulator, 2026-11-30).
        UserDefaults.standard.removeObject(forKey: Seeding.goalKey)
        UserDefaults.standard.removeObject(forKey: Seeding.cellularKey)
        UserDefaults.standard.removeObject(forKey: ExtraTrackers.key)
        UserDefaults.standard.removeObject(forKey: LocalNetwork.askedKey)
        UserDefaults.standard.removeObject(forKey: KeepAlive.key)
        UserDefaults.standard.removeObject(forKey: Notifier.finishedKey)
        UserDefaults.standard.removeObject(forKey: Notifier.attentionKey)
        UserDefaults.standard.removeObject(forKey: Notifier.askedKey)
        for record in (try? store.downloads()) ?? [] {
            guard let id = record.id else { continue }
            // Best effort: a file that is already gone is the state we want.
            engine.discardPartial(id)
            if let name = record.fileName, record.state == .completed {
                try? FileManager.default.removeItem(at: engine.directory.appending(path: name))
            }
            try? store.remove(id: id)
        }
        // A file kept by "Remove from list, keep file" has no record left; a test run that starts
        // from a reset must not meet it, or a new download of the same name becomes "name 2".
        // Best effort, as above.
        for folder in [engine.directory, Self.partials] {
            for item in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
                try? FileManager.default.removeItem(at: item)
            }
        }
    }

    // MARK: - Continued processing

    private func submitContinuedTask() {
        guard !requested, !continuedUnavailable, Date().timeIntervalSince(continuedRefusedAt) > 30,
              UIApplication.shared.applicationState != .background else { return }
        requested = true
        // Each request needs a fresh identifier under the permitted wildcard, registered first.
        let identifier = Self.taskPrefix + UUID().uuidString.prefix(8)
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
            guard let task = task as? BGContinuedProcessingTask else { return }
            nonisolated(unsafe) let handed = task
            MainActor.assumeIsolated { self?.attach(handed) }
        }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: "Ferry", subtitle: "Downloading")
        request.strategy = .fail
        do {
            guard registered else { throw CocoaError(.featureUnsupported) }
            try BGTaskScheduler.shared.submit(request)
            note("continued-submitted")
        } catch {
            requested = false
            continuedRefusedAt = Date()
            if (error as? BGTaskScheduler.Error)?.code == .unavailable { continuedUnavailable = true }
            note("continued-submit-failed \(error)")
        }
    }

    /// A web download waiting its turn or running; paused and failed ones wait on the owner.
    private var hasWork: Bool {
        // One set to start later, or waiting for room, has nothing to do yet.
        let free = freeSpace()
        return ((try? store.unfinished()) ?? []).contains {
            $0.kind != .torrent && ($0.state == .active || ($0.state == .queued && $0.startAllowed(freeSpace: free)))
        }
    }

    private func attach(_ task: BGContinuedProcessingTask) {
        self.task = task
        shownSubtitle = ""
        progress = ContinuedProgress()
        stopping = false
        updateSuspension()
        // iOS can hand the task over after the queue already went idle, and start() has then
        // finished; nothing else would end it, and the banner stayed (owner, 2026-11-18).
        guard working else {
            note("continued-running-idle")
            finishTask(success: true)
            return
        }
        task.progress.totalUnitCount = 1
        task.expirationHandler = { [weak self] in
            Task { @MainActor in self?.expire() }
        }
        note("continued-running")
    }

    /// The system wants the time back: save, hand the running download to the session, finish.
    private func expire() {
        // iOS calls this both for Stop on its banner and for taking the time back, and gives no
        // way to tell which (Apple forums 818889, 2026). Every expiry seen on the phone was the
        // owner's Stop, so it pauses: handing off kept downloading after Stop with nothing in
        // Ferry to resume (owner, iPhone 13, 2026-11-19). If iOS ever does end it, the owner
        // finds paused rows with Resume, which is honest and one tap away.
        note("continued-expired state=\(appState)")
        // Reaching Stop takes the Lock Screen or Notification Center, so Ferry is no longer
        // active then. Expired while Ferry is on screen and active, it was iOS, not the owner
        // (iPhone 13, 2026-11-22 and 2026-11-30: 6 and 9 s into a task, bytes moving), and
        // pausing the whole queue under the owner's eyes was wrong. The downloads carry on and,
        // at most every 30 s, a fresh task is asked for so leaving Ferry keeps them going.
        if UIApplication.shared.applicationState == .active {
            finishTask(success: true)
            if Date().timeIntervalSince(lastInUseRequest) > 30 {
                lastInUseRequest = Date()
                submitContinuedTask()
            }
            return
        }
        stopAtOwnersWord()
    }

    private var lastInUseRequest = Date.distantPast

    /// Pauses everything that would download, running or waiting, each keeping its bytes and
    /// showing Resume, and ends the task without a hand-off.
    private func stopAtOwnersWord() {
        // Ended with success alone, iOS's banner read as finished. Said before stopping: the
        // run ends the task as soon as the engine goes idle.
        stopping = true
        pausingAll = true
        // Now, not only when done: with no task left to hold it, the store was still suspended
        // and every row's Paused was refused (simulator, 2026-11-30).
        updateSuspension()
        task?.updateTitle("Paused", subtitle: "Open Ferry to resume")
        Task {
            defer {
                pausingAll = false
                updateSuspension()
            }
            await engine.stop()
            // A scheduled download lent to iOS's session would still start at its time with the
            // row saying Paused. Its chunks have not begun, so they are withdrawn; the next
            // start takes it back from the engine (start()), which here would undo the Stop.
            // Asked of the session, not of lentIDs: a lend under way records its id only after
            // its chunks exist, and one that had not begun its hand-off sees `stopping`.
            let begun = await handoff.cancelUnstarted()
            note("stop-withdrew-lent begun=\(begun)")
            for record in (try? store.unfinished()) ?? [] where record.kind != .torrent && (record.state == .queued || record.state == .active) {
                guard let id = record.id else { continue }
                do {
                    try store.update(id) { $0.state = .paused }
                } catch {
                    note("stop-pause-failed id=\(id) \(error)")
                }
            }
            AppModel.shared.refresh()
            finishTask(success: true, summarize: false)
        }
    }

    /// Ends the task with words that say what the run did; Stop keeps its own "Paused".
    private func finishTask(success: Bool, summarize: Bool = true) {
        requested = false
        guard let task else { return }
        if summarize {
            let unfinished = (try? store.unfinished()) ?? []
            let failed = unfinished.filter { $0.kind != .torrent && $0.state == .failed && $0.updatedAt >= runBegan }.count
            let free = freeSpace()
            let waiting = unfinished.filter {
                $0.kind != .torrent && ($0.state == .active || ($0.state == .queued && $0.startAllowed(freeSpace: free)))
            }.count
            let finished: (count: Int, bytes: Int64) = (try? store.finishedTotals(in: runBegan..<Date().addingTimeInterval(1))) ?? (0, 0)
            let words = ContinuedProgress.summary(finished: finished.count, failed: failed, waiting: waiting, bytes: finished.bytes)
            task.updateTitle(words.title, subtitle: words.subtitle)
            // A full ring when the run is done; one with work left stays as far as it got.
            if waiting == 0 { task.progress.completedUnitCount = task.progress.totalUnitCount }
        }
        task.setTaskCompleted(success: success)
        self.task = nil
        note("continued-completed success=\(success)")
        updateSuspension()
    }

    // MARK: - Store suspension

    /// The shared store must not hold a lock when iOS suspends the process (0xdead10cc), but
    /// suspending it whenever the app leaves the screen also refused every checkpoint the engine
    /// saved while running in the background, so a resume repeated minutes of work (found on
    /// device, 2026-11-17). It is suspended only when nothing is running: in the background,
    /// with no continued-processing task and no session events being handled.
    private func updateSuspension() {
        // The state this runner tracked from the event, not UIApplication's: on the way back to
        // the foreground iOS still reports background, which left the store suspended while
        // Ferry was on screen and every checkpoint refused (iPhone 13, 2026-11-19).
        let background = appState != "active"
        // The keep-alive holds the process running, so torrents keep writing to the store.
        let suspended = background && task == nil && !handlingSessionEvents && !pausingAll && !lending && !keepAlive.playing
            && !parkingTorrents
        storeSuspension.set(wanted: suspended)
    }

    /// The system woke the app for hand-off events; the store stays usable until they are handled.
    func handleSessionEvents(completion: @escaping @Sendable () -> Void) {
        handlingSessionEvents = true
        updateSuspension()
        handoff.setEventsCompletion { [weak self] in
            Task { @MainActor in
                self?.handlingSessionEvents = false
                self?.updateSuspension()
                completion()
            }
        }
    }

    // MARK: - Progress and log

    /// Once a second while the process runs: report progress in MiB to the system, which treats
    /// a task that stops advancing as stalled (decision 0002), and log a sample.
    private func sample() async {
        while !Task.isCancelled {
            let live = latest.get()
            // Across the whole queue: the store has every download's saved bytes, including
            // what a hand-off moved, and the engine's live count is fresher for the running one.
            let interval = signposter.beginInterval("sample")
            let sums = (try? store.webByteTotals(finishedSince: runBegan)) ?? (received: 0, total: 0)
            let running = ((try? store.unfinished()) ?? []).filter { $0.state == .active }
            SpeedLimit.updateShares(web: running.count { $0.kind != .torrent }, torrent: running.count { $0.kind == .torrent })
            // Unreadable while the store is suspended: the last answer stands, so a keep-alive a
            // call interrupted is still wanted when the call ends.
            if let rows = try? store.unfinished() {
                let torrentWork = rows.contains {
                    $0.kind == .torrent && ($0.state == .active || ($0.state == .queued && hold == nil))
                }
                let sharing = await !(torrents?.seedingIDs.isEmpty ?? true)
                // Away, the engine has let its sharers go; the rows still say what is to be shared.
                let toShare = torrentsAway && !((try? store.downloads(matching: .seeding)) ?? []).isEmpty
                torrentsBusy = torrentWork || sharing || toShare
            }
            applyKeepAlive()
            if keepAlive.playing, sampleCount % 60 == 0 { noteBattery() }
            var bytes = sums.received
            let total = sums.total
            // Checking a checksum is work too: hashing a 6 GB file moved no bytes for over 30 s,
            // and iOS failed the task, which Ferry then took for the owner's Stop.
            var checked: Int64 = 0
            var toCheck: Int64 = 0
            // Each running download's live count is ahead of its last saved checkpoint.
            for live in live {
                if let saved = try? store.download(live.downloadID), saved.kind != .torrent, saved.state != .failed {
                    bytes += max(0, live.receivedBytes - saved.receivedBytes)
                }
                if let hashed = live.checkedBytes {
                    checked += hashed
                    toCheck += live.totalBytes ?? hashed
                }
            }
            let done = bytes + checked
            let now = Date()
            if let task, !stopping {
                // Queue-wide, so it only grows: per-download progress fell to zero each time
                // the queue moved on, and iOS expired the task 23 s after the first such drop
                // (on battery, 2026-11-17).
                progress.record(done: done, expected: total + toCheck, at: now)
                task.progress.totalUnitCount = progress.total
                task.progress.completedUnitCount = progress.completed
                if progress.stalled(at: now) {
                    // Nothing can move now (a retry wait, a server not answering): ended here,
                    // in Ferry's words, before iOS posts a failure the owner cannot clear.
                    note("continued-stalled")
                    finishTask(success: true)
                } else {
                    let (title, subtitle) = banner(received: bytes, total: total)
                    if title + subtitle != shownSubtitle {
                        shownSubtitle = title + subtitle
                        task.updateTitle(title, subtitle: subtitle)
                    }
                }
            } else if task == nil, done > lastDone, appState == "active", working, !stopping {
                // Moving again after a stall ended the task: ask for one while Ferry is in use,
                // so leaving it keeps the download going.
                submitContinuedTask()
            }
            lastDone = done
            queueBytes = bytes
            signposter.endInterval("sample", interval)
            log?.row(bytes: bytes, state: appState)
            sampleCount += 1
            if handedOff, sampleCount % 5 == 0 {
                note(await handoff.snapshot())
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// One banner for the whole queue, as iOS shows one per request: the file when there is
    /// one, the count when there are several (naming only the first hid the rest, owner,
    /// 2026-11-19), and how far the run has come.
    private func banner(received: Int64, total: Int64) -> (String, String) {
        let free = freeSpace()
        let waiting = ((try? store.unfinished()) ?? []).filter {
            $0.kind != .torrent && ($0.state == .active || ($0.state == .queued && $0.startAllowed(freeSpace: free)))
        }
        let title: String
        switch waiting.count {
        case 0: title = "Finishing"
        case 1: title = waiting[0].displayName
        default: title = "\(waiting.count) downloads"
        }
        // A total only when every size is known, as in Up next: "37 MB of 6.2 GB" across four
        // downloads named one file's size (iPhone 13, 2026-11-19).
        let sized = waiting.allSatisfy { ($0.totalBytes ?? 0) > 0 }
        let subtitle = sized && total > 0 ? "\(Format.bytes(received)) of \(Format.bytes(total))"
            : received > 0 ? "\(Format.bytes(received)) so far" : "Starting"
        return (title, subtitle)
    }

    private var appState = "active"
    private var sampleCount = 0
    /// The last queue-wide byte count, so event rows and sample rows count the same thing.
    private var queueBytes: Int64 = 0

    private func observeNetwork() {
        path.pathUpdateHandler = { [weak self] update in
            let connected = update.status == .satisfied
            let cellular = update.usesInterfaceType(.cellular)
            Task { @MainActor in
                guard let self else { return }
                self.connected = connected
                self.cellular = cellular
                Seeding.onCellular.withLock { $0 = cellular || UserDefaults.standard.bool(forKey: "ferryPretendCellular") }
                self.note("network \(connected ? "up" : "down")\(cellular ? " cellular" : "")")
                await self.torrents?.networkChanged()
                await self.reevaluate()
            }
        }
        path.start(queue: DispatchQueue(label: "com.halderworks.ferry.path"))
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.reevaluate() }
        }
        Task { await reevaluate() }
    }

    /// Holds or releases the queue from the network, Low Power Mode and the owner's two
    /// settings, read afresh each time. `-ferryPretendOffline YES`, `-ferryPretendCellular YES`
    /// and `-ferryPretendLowPower YES` play a phone with no connection, on cellular or in Low
    /// Power Mode for the UI tests, through this same path.
    func reevaluate() async {
        let defaults = UserDefaults.standard
        let next = QueueHold.decide(
            connected: connected && !defaults.bool(forKey: "ferryPretendOffline"),
            cellular: cellular || defaults.bool(forKey: "ferryPretendCellular"),
            cellularAllowed: QueueRules.useCellular,
            lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled || defaults.bool(forKey: "ferryPretendLowPower"),
            pauseInLowPower: QueueRules.pauseInLowPower
        )
        guard next != hold else { return }
        hold = next
        note("hold \(next.map { "\($0)" } ?? "none")")
        await engine.setNetworkAvailable(next == nil)
        // Torrents wait by the same rule; until 2026-11-30 they ran on cellular and in Low Power Mode.
        await torrents?.setHold(next)
    }

    private func observeAppState() {
        let center = NotificationCenter.default
        let pairs: [(Notification.Name, String, String)] = [
            (UIApplication.didEnterBackgroundNotification, "background", "enter-background"),
            (UIApplication.willEnterForegroundNotification, "active", "enter-foreground"),
            (UIApplication.protectedDataWillBecomeUnavailableNotification, "locked", "device-locked"),
            (UIApplication.protectedDataDidBecomeAvailableNotification, "background", "device-unlocked"),
        ]
        for (name, event) in pairs.map({ ($0.0, $0.2) }) {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // From the app's real state: the lock and unlock notifications arrive in
                    // either order around a return to the foreground.
                    let application = UIApplication.shared
                    // willEnterForeground arrives while the state still reads background.
                    if event == "enter-foreground" || application.applicationState != .background {
                        self.appState = "active"
                    } else {
                        self.appState = application.isProtectedDataAvailable ? "background" : "locked"
                    }
                    self.note(event)
                    if event == "enter-foreground" { Task { await ExtraTrackers.refresh() } }
                    if event == "enter-background" {
                        self.lendScheduled()
                        self.saveTorrents()
                    }
                    self.applyKeepAlive()
                    self.updateSuspension()
                }
            }
        }
    }

    /// Plays the silence while the owner wants it, Ferry is off screen and a torrent has work;
    /// stops it the moment the torrents are idle or Ferry is back on screen, where it is not needed.
    private func applyKeepAlive() {
        let was = keepAlive.playing
        keepAlive.set(KeepAlive.enabled && appState != "active" && torrentsBusy)
        stepTorrentsAside(appState != "active" && !keepAlive.playing)
        // Each time, not only on a change: a call stops the silence without the runner asking.
        updateSuspension()
        guard keepAlive.playing != was else { return }
        // The battery level goes in the log while it plays: its cost is decision 0002's open question.
        UIDevice.current.isBatteryMonitoringEnabled = keepAlive.playing
        if keepAlive.playing { noteBattery() }
    }

    /// Off screen with nothing keeping Ferry running, iOS suspends it and closes every socket, so
    /// torrents go back to the queue with their resume data first, under a short background task
    /// with the store held open; they carry on when Ferry is back or the keep-alive plays.
    private func stepTorrentsAside(_ away: Bool) {
        guard let torrents, away != torrentsAway else { return }
        torrentsAway = away
        parkingTorrents = true
        let application = UIApplication.shared
        var background = UIBackgroundTaskIdentifier.invalid
        background = application.beginBackgroundTask(withName: "ferry.torrents-away") {
            application.endBackgroundTask(background)
        }
        Task {
            await torrents.setAway(away)
            parkingTorrents = false
            updateSuspension()
            application.endBackgroundTask(background)
        }
    }

    private func noteBattery() {
        let device = UIDevice.current
        let state = switch device.batteryState {
        case .unplugged: "unplugged"
        case .charging: "charging"
        case .full: "full"
        default: "unknown"
        }
        note("battery level=\(String(format: "%.2f", device.batteryLevel)) \(state)")
    }

    /// Saves each running torrent's resume data on leaving the screen, under a short background
    /// task, since iOS may end Ferry from there without another word (PLAN.md Phase 4).
    private func saveTorrents() {
        guard let torrents else { return }
        let application = UIApplication.shared
        var task = UIBackgroundTaskIdentifier.invalid
        task = application.beginBackgroundTask(withName: "Save torrents") {
            application.endBackgroundTask(task)
        }
        Task {
            await torrents.saveAll()
            application.endBackgroundTask(task)
        }
    }

    /// Hands each download set to start later to the background session with its time, so it
    /// starts then with Ferry closed (PLAN.md Phase 3b). Prepared under a short background
    /// task, as leaving gives only seconds; one that cannot be handed off starts the next time
    /// Ferry runs after its time.
    private func lendScheduled() {
        let now = Date()
        let due = ((try? store.unfinished()) ?? []).filter { ($0.startAfter ?? .distantPast) > now && $0.kind == .http && $0.state == .queued }
        // iOS's session cannot be held to a speed limit, and Settings promises every download
        // shares it; with one set, a scheduled download starts when Ferry next runs after its time.
        guard !due.isEmpty, SpeedLimit.value == nil else { return }
        let application = UIApplication.shared
        var background = UIBackgroundTaskIdentifier.invalid
        background = application.beginBackgroundTask(withName: "ferry.lend-scheduled") {
            application.endBackgroundTask(background)
        }
        lending = true
        Task {
            defer {
                lending = false
                updateSuspension()
                application.endBackgroundTask(background)
            }
            let lent = await engine.lentIDs
            for record in due {
                guard let id = record.id, !lent.contains(id), let url = URL(string: record.url) else { continue }
                do {
                    guard try await engine.prepareForLater(id) != nil else {
                        note("lend-skipped id=\(id) no ranges or validator")
                        continue
                    }
                    // Stop may have come while this one was prepared (simulator, 2026-11-30: the
                    // hand-off landed 5 s after Stop and started at its time). Checked with no
                    // await before handOff, so Stop cannot slip between the two.
                    guard !stopping, (try store.download(id))?.state == .queued else {
                        note("lend-skipped id=\(id) stopped")
                        continue
                    }
                    if try handoff.handOff(downloadID: id, url: url, earliestBegin: record.startAfter, cellular: QueueRules.useCellular) > 0 {
                        await engine.lend([id])
                    }
                } catch {
                    note("lend-failed id=\(id) \(error)")
                }
            }
        }
    }

    func note(_ event: String) {
        log?.row(bytes: queueBytes, state: appState, note: event)
        EventLog.shared.append("\(appState) bytes=\(queueBytes) \(event)")
    }
}

/// Each download's last progress report, written from the engine's queues and read by the
/// sampler and the model's beat. A report for one no longer running counts for nothing: the
/// store's saved bytes have caught up with it.
private final class LatestProgress: Sendable {
    private let value = Mutex<[Int64: DownloadEngine.Progress]>([:])
    func set(_ progress: DownloadEngine.Progress) { value.withLock { $0[progress.downloadID] = progress } }
    func get() -> [DownloadEngine.Progress] { value.withLock { Array($0.values) } }
}

/// The owner's speed limit for all downloads together, in bytes a second, 0 for none; read by
/// the engine on every read, so a change applies at once.
enum SpeedLimit {
    /// Each kind's part of the limit while both run, in proportion to how many of each run;
    /// set each second by the runner's beat, since the web engine reads it on every read.
    static let shares = Mutex((web: Int64?.none, torrent: Int64?.none))

    static func updateShares(web: Int, torrent: Int) {
        let limit = value
        shares.withLock { shares in
            guard let limit, web + torrent > 0, web > 0, torrent > 0 else {
                shares = (limit, limit)
                return
            }
            let total = Int64(web + torrent)
            shares = (max(1, limit * Int64(web) / total), max(1, limit * Int64(torrent) / total))
        }
    }

    static let key = "speedLimit"
    /// Decimal units, as every speed Ferry shows.
    static let choices = [0, 512_000, 1_000_000, 2_000_000, 5_000_000, 10_000_000, 20_000_000]
    static var value: Int64? {
        let stored = UserDefaults.standard.integer(forKey: key)
        return stored > 0 ? Int64(stored) : nil
    }
    static func title(_ choice: Int) -> String {
        choice == 0 ? "No limit" : Format.speed(Double(choice))
    }
}

/// The owner's two rules for when the queue may run; both apply at once when changed.
enum QueueRules {
    static let cellularKey = "useCellular"
    static let lowPowerKey = "pauseInLowPower"
    /// On unless turned off: a download manager that waits for Wi-Fi out of the box looks broken.
    static var useCellular: Bool { UserDefaults.standard.object(forKey: cellularKey) as? Bool ?? true }
    static var pauseInLowPower: Bool { UserDefaults.standard.bool(forKey: lowPowerKey) }
}

/// The owner's sharing rules for finished torrents, read by the torrent engine each beat.
enum Seeding {
    enum Goal: String, CaseIterable, Identifiable {
        case off, size, twice, always
        var id: Self { self }
        var title: String {
            switch self {
            case .off: "Off"
            case .size: "Until it has sent its size"
            case .twice: "Until it has sent twice its size"
            case .always: "Until you stop it"
            }
        }
        /// What a finished torrent's row keeps: times its size to send, 0 for no end.
        var ratio: Double? {
            switch self {
            case .off: nil
            case .size: 1
            case .twice: 2
            case .always: 0
            }
        }
    }

    static let goalKey = "seedGoal"
    static let cellularKey = "seedOnCellular"
    /// Off unless chosen: sharing sends data the owner did not ask to send.
    static var goal: Goal { UserDefaults.standard.string(forKey: goalKey).flatMap(Goal.init) ?? .off }
    /// Written by the runner's network monitor, read from the torrent engine's actor.
    static let onCellular = Mutex(false)
    /// Cellular data is for the owner's own downloads unless they allow sharing on it too.
    static var allowedNow: Bool { !onCellular.withLock { $0 } || UserDefaults.standard.bool(forKey: cellularKey) }
}

/// The owner's Extra trackers: a public list fetched at most daily, kept in the app group, and
/// added to each torrent below its own trackers (PLAN.md Phase 4).
enum ExtraTrackers {
    static let key = "extraTrackers"
    /// ngosang/trackerslist's best: the most used public list, about 20 trackers checked daily.
    /// `-ferryTrackerSource <url>` points the UI tests at the local server instead.
    static var source: URL {
        UserDefaults.standard.string(forKey: "ferryTrackerSource").flatMap(URL.init(string:))
            ?? URL(string: "https://raw.githubusercontent.com/ngosang/trackerslist/master/trackers_best.txt")!
    }
    static var enabled: Bool { UserDefaults.standard.bool(forKey: key) }
    static let file: URL? = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AppModel.appGroup)?
        .appending(path: "Library/Caches/extra-trackers.txt")
    /// What the torrent engine adds, read from its actor; empty while the switch is off.
    static let current = Mutex<[String]>([])

    static func load() {
        let list = enabled ? file.map(TrackerList.cached) ?? [] : []
        current.withLock { $0 = list }
    }

    /// Fetches the list when it is a day old; a failure keeps the one in use and is logged.
    static func refresh() async {
        load()
        guard enabled, let file else { return }
        do {
            let list = try await TrackerList.refresh(from: source, into: file) { url in
                try await URLSession.shared.data(from: url).0
            }
            current.withLock { $0 = list }
        } catch {
            EventLog.shared.append("extra-trackers-failed \(error)")
        }
    }
}

/// Local Network access, which LSD, UPnP and NAT-PMP need and iOS asks for the first time a
/// torrent runs. iOS offers no way to read the answer; a Bonjour browser for Ferry's own service
/// type waits with "policy denied" when access was refused (Apple TN3179).
enum LocalNetwork {
    static let askedKey = "localNetworkAsked"
    static var asked: Bool { UserDefaults.standard.bool(forKey: askedKey) }

    /// Whether access was refused; nil when iOS has not said within 2 s. Only asked once iOS has
    /// put the question, so checking never asks it out of context.
    @MainActor
    static func refused() async -> Bool? {
        if UserDefaults.standard.bool(forKey: "ferryPretendLocalNetworkRefused") { return true }
        guard asked else { return nil }
        let browser = NWBrowser(for: .bonjour(type: "_ferry._tcp", domain: nil), using: .tcp)
        defer { browser.cancel() }
        return await withCheckedContinuation { (done: CheckedContinuation<Bool?, Never>) in
            let answered = Mutex(false)
            let finish: @Sendable (Bool?) -> Void = { value in
                guard answered.withLock({ let first = !$0; $0 = true; return first }) else { return }
                done.resume(returning: value)
            }
            browser.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(false)
                case .waiting(let error), .failed(let error):
                    if case .dns(let code) = error, code == kDNSServiceErr_PolicyDenied { finish(true) } else { finish(nil) }
                default: break
                }
            }
            browser.start(queue: .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { finish(nil) }
        }
    }
}

/// The owner's "Downloads at once", read by the engine each time a slot frees.
enum DownloadsAtOnce {
    static let key = "downloadsAtOnce"
    /// Three: several small files move together, while each download already opens up to 8
    /// connections, so more would mostly split the same bandwidth.
    static let standard = 3
    static let range = 1...10
    static var value: Int {
        let stored = UserDefaults.standard.integer(forKey: key)
        return stored == 0 ? standard : min(max(stored, range.lowerBound), range.upperBound)
    }
}

/// Lets the hand-off, created before the runner finishes initialising, log through it.
private final class LogRelay: @unchecked Sendable {
    // Set once on the main actor right after init, before any hand-off event can fire.
    weak var runner: BackgroundRunner?

    func note(_ event: String) {
        Task { @MainActor [weak self] in self?.runner?.note(event) }
    }
}

/// Every event, always on, in Library/Logs/events.log, so what a process relaunched in the
/// background did can be read afterwards; the file is cut to its newest half past 512 KB.
final class EventLog: Sendable {
    static let shared = EventLog()
    private let url = URL.libraryDirectory.appending(path: "Logs/events.log")
    private let lock = Mutex(())

    func append(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let data = Data("\(stamp) pid=\(getpid()) \(line)\n".utf8)
        lock.withLock { _ in
            // Best effort: diagnostics must never stop a download.
            let manager = FileManager.default
            try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !manager.fileExists(atPath: url.path) { manager.createFile(atPath: url.path, contents: nil) }
            if let size = (try? manager.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 512 << 10,
               let existing = try? Data(contentsOf: url) {
                try? existing.suffix(size / 2).write(to: url)
            }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }
}

/// One CSV per measured run in Library/Logs, in BGSpike's format so
/// `spikes/bgthroughput/tools/analyze.py` reads it: seconds since start (wall clock, so time
/// suspended counts), bytes so far, app state, and a note for events.
final class MeasurementLog: Sendable {
    let url: URL
    private let startDate = Date()
    private let handle: Mutex<FileHandle>

    init() throws {
        let directory = URL.libraryDirectory.appending(path: "Logs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: startDate).replacingOccurrences(of: ":", with: "-")
        url = directory.appending(path: "run-ferry-\(stamp).csv")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = Mutex(try FileHandle(forWritingTo: url))
        write("t_seconds,bytes,state,note")
    }

    func row(bytes: Int64, state: String, note: String = "") {
        let safeNote = note.replacingOccurrences(of: ",", with: ";").replacingOccurrences(of: "\n", with: " ")
        write(String(format: "%.1f", Date().timeIntervalSince(startDate)) + ",\(bytes),\(state),\(safeNote)")
    }

    private func write(_ line: String) {
        handle.withLock { fileHandle in
            // Best effort: a failed log line must not stop the run it is recording.
            try? fileHandle.write(contentsOf: Data((line + "\n").utf8))
        }
    }
}

/// The store's suspension: wanted or not as the runner decides on the main actor, and held off
/// while a hand-off chunk is written from the session's queue, so the write is never refused.
final class StoreSuspension: Sendable {
    private let state = Mutex((wanted: false, delivering: 0))

    func set(wanted: Bool) {
        state.withLock { state in
            state.wanted = wanted
            Store.setSuspended(wanted && state.delivering == 0)
        }
    }

    /// Runs one delivery with the process held awake and the store resumed. Ferry may be in the
    /// background with nothing else keeping it running, so the write gets its own assertion.
    func delivering(_ body: () -> Void) {
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        ProcessInfo.processInfo.performExpiringActivity(withReason: "ferry.handoff-write") { expired in
            held.signal()
            if !expired { release.wait() }
        }
        held.wait()
        state.withLock { state in
            state.delivering += 1
            Store.setSuspended(false)
        }
        body()
        state.withLock { state in
            state.delivering -= 1
            if state.delivering == 0, state.wanted { Store.setSuspended(true) }
        }
        release.signal()
    }
}
