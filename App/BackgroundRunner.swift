import BackgroundTasks
import FerryKit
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
    private let latest = LatestProgress()
    private let path = NWPathMonitor()
    /// Whether the device has a route; the engine holds the queue while it has none.
    private(set) var online = true
    private var task: BGContinuedProcessingTask?
    /// True from submit until the task finishes, so a second scene activation cannot submit twice.
    private var requested = false
    /// True while start() runs the queue; a task iOS hands over after it went idle ends at once.
    private var working = false
    /// When this run of the queue began: the task's progress counts what finished since then.
    private var runBegan = Date()
    /// The subtitle on iOS's progress banner, so it is set only when it changes.
    private var shownSubtitle = ""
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
        options.speedLimit = { SpeedLimit.value }
        // `-ferryFreeSpace N` pretends the disk has N bytes free, for the space-wait UI test.
        if let free = UserDefaults.standard.object(forKey: "ferryFreeSpace") as? Int64 ?? (UserDefaults.standard.string(forKey: "ferryFreeSpace")).flatMap(Int64.init) {
            options.freeSpace = { _ in free }
        }
        engine = DownloadEngine(store: store, directory: directory, partials: Self.partials, options: options, onProgress: { progress in
            latest.set(progress)
        }, onEvent: { event in
            logRelay.note(event)
        })
        let engine = self.engine
        handoff = RangeHandoff(store: store, partialFile: { engine.partialFile(for: $0) }) { event in
            logRelay.note(event)
        }
        logRelay.runner = self
        observeAppState()
        observeNetwork()
        Task { await sample() }
    }

    /// Each running download's freshest byte count, newer than the store's last checkpoint.
    func liveProgress() -> [DownloadEngine.Progress] {
        latest.get()
    }

    /// Starts the queue and, while the app is on screen, asks for continued processing time.
    func start() {
        guard !measurementEnded, !starting else { return }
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
            handedOff = false
            working = true
            if task == nil { runBegan = Date() }
            await engine.start()
            // iOS shows the request as a "Downloading" banner, so ask only when something will
            // download: opening Ferry with nothing queued showed it anyway (owner, 2026-11-18).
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
        for url in urls {
            // Several copies make a queue long enough for a 10-minute window.
            for _ in 0..<max(1, defaults.integer(forKey: "ferryAddCount")) {
                do {
                    try store.add(url: url)
                } catch {
                    note("add-failed \(error)")
                }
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
                    INSERT INTO download (url, kind, state, fileName, totalBytes, receivedBytes, priority, createdAt, updatedAt, startedAt, finishedAt, attempts, host)
                    VALUES (?, 'http', 'completed', ?, ?, ?, 0, ?, ?, ?, ?, 1, 'mirror.example.org')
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
        for record in (try? store.downloads()) ?? [] {
            guard let id = record.id else { continue }
            // Best effort: a file that is already gone is the state we want.
            try? FileManager.default.removeItem(at: engine.partialFile(for: id))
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
        guard !requested, UIApplication.shared.applicationState != .background else { return }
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
            note("continued-submit-failed \(error)")
        }
    }

    /// A web download waiting its turn or running; paused and failed ones wait on the owner.
    private var hasWork: Bool {
        ((try? store.unfinished()) ?? []).contains { $0.kind == .http && ($0.state == .queued || $0.state == .active) }
    }

    private func attach(_ task: BGContinuedProcessingTask) {
        self.task = task
        shownSubtitle = ""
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
        note("continued-expired")
        Task {
            let running = await engine.runningIDs
            await engine.stop()
            for id in running {
                guard let record = try? store.download(id), let url = URL(string: record.url) else { continue }
                do {
                    if try handoff.handOff(downloadID: id, url: url) > 0 { handedOff = true }
                } catch {
                    note("handoff-failed id=\(id) \(error)")
                }
            }
            // iOS shows a task that ends unsuccessfully as "Task Failed"; with a hand-off the
            // download goes on, so that would be untrue.
            finishTask(success: handedOff)
        }
    }

    private func finishTask(success: Bool) {
        requested = false
        guard let task else { return }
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
        let background = UIApplication.shared.applicationState == .background
        let suspended = background && task == nil && !handlingSessionEvents
        Store.setSuspended(suspended)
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
            var bytes = sums.received
            let total = sums.total
            // Each running download's live count is ahead of its last saved checkpoint.
            for progress in live {
                if let saved = try? store.download(progress.downloadID), saved.kind == .http, saved.state != .failed {
                    bytes += max(0, progress.receivedBytes - saved.receivedBytes)
                }
            }
            if let task {
                // Queue-wide, so it only grows: per-download progress fell to zero each time
                // the queue moved on, and iOS expired the task 23 s after the first such drop
                // (on battery, 2026-11-17).
                let mib: Int64 = 1 << 20
                let completed = max(task.progress.completedUnitCount, bytes / mib)
                task.progress.totalUnitCount = max(task.progress.totalUnitCount, total / mib, completed + 1)
                task.progress.completedUnitCount = completed
                // Which file, and how many after it, rather than a fixed "Downloading".
                let subtitle = bannerSubtitle(running: await engine.runningIDs.min())
                if subtitle != shownSubtitle {
                    shownSubtitle = subtitle
                    task.updateTitle("Ferry", subtitle: subtitle)
                }
            }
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

    private func bannerSubtitle(running id: Int64?) -> String {
        let waiting = ((try? store.unfinished()) ?? []).filter { $0.kind == .http && ($0.state == .queued || $0.state == .active) }
        guard let id, let current = waiting.first(where: { $0.id == id }) else {
            return waiting.isEmpty ? "Finishing" : "Starting"
        }
        let more = waiting.count - 1
        return more > 0 ? "\(current.displayName) · \(more) more" : current.displayName
    }

    private var appState = "active"
    private var sampleCount = 0
    /// The last queue-wide byte count, so event rows and sample rows count the same thing.
    private var queueBytes: Int64 = 0

    private func observeNetwork() {
        path.pathUpdateHandler = { [weak self] update in
            let available = update.status == .satisfied
            Task { @MainActor in
                guard let self, self.online != available else { return }
                self.online = available
                self.note("network \(available ? "up" : "down")")
                await self.engine.setNetworkAvailable(available)
            }
        }
        path.start(queue: DispatchQueue(label: "com.halderworks.ferry.path"))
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
                    self.updateSuspension()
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
