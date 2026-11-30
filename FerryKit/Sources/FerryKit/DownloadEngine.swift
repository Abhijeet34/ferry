import Foundation

/// Runs the store's HTTP downloads, highest priority first and up to `downloadsAtOnce` together,
/// until the queue is empty or `stop()` is called. Each download is written to `<id>` inside `partials`, a private
/// folder outside `directory`, and moved into `directory` under its probed, sanitized name only
/// once it is complete and, when a SHA-256 was supplied, matches it. Files and other apps never
/// see a half-written or unverified file.
public actor DownloadEngine {
    public struct Progress: Sendable, Equatable {
        public var downloadID: Int64
        public var receivedBytes: Int64
        public var totalBytes: Int64?
        /// Bytes of the finished file hashed so far; nil while bytes are still arriving.
        public var checkedBytes: Int64?
    }

    public struct Options: Sendable {
        public var connections = 8
        public var userAgent: String?
        public var configuration: URLSessionConfiguration = .ephemeral
        public var retryBaseDelay: Duration = .milliseconds(500)
        public var checkpointInterval: Duration = .seconds(1)
        /// Waits after a failure that may pass, such as no route or a busy server; the download
        /// fails for good only after the last one.
        public var retryDelays: [Duration] = [.seconds(5), .seconds(15), .seconds(45), .seconds(120), .seconds(300), .seconds(300), .seconds(300), .seconds(300)]
        /// Bytes free for `directory`; the default asks the volume, a test supplies its own.
        public var freeSpace: @Sendable (URL) -> Int64? = { url in
            try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        }

        /// Where a finished file goes, asked each time one finishes so a change applies at once.
        public var saveTarget: @Sendable () -> SaveTarget = { .ferry }

        /// How many downloads run together, asked each time a slot frees or `start()` is called,
        /// so a change applies without a restart. Below 1 counts as 1.
        public var downloadsAtOnce: @Sendable () -> Int = { 1 }

        /// Bytes a second for all downloads together, asked on each read; nil is no limit.
        public var speedLimit: @Sendable () -> Int64? = { nil }
        /// A media link's title and streams for a page and a yt-dlp format, asked again before
        /// every run, since stream links expire (PLAN.md Phase 4b). The app reads them with
        /// yt-dlp; nil format means the first Ferry offers. Unset, media links fail.
        public var resolveMedia: @Sendable (_ page: String, _ format: String?) async throws -> MediaFound = { _, _ in
            throw DownloadError.mediaUnavailable
        }

        public init() {}
    }

    /// Where the owner wants finished files.
    public enum SaveTarget: Sendable {
        /// Ferry's own folder, `directory`.
        case ferry
        /// A folder the owner picked, resolved from `bookmark`, which the record keeps.
        case folder(URL, bookmark: Data)
        /// A folder was picked but cannot be found now, such as a drive that was unplugged.
        case unavailable
    }

    private let store: Store
    public nonisolated let directory: URL
    /// Private: under Application Support in the app, never inside `directory`.
    public nonisolated let partials: URL
    private let options: Options
    private let onProgress: @Sendable (Progress) -> Void
    private let onEvent: @Sendable (String) -> Void
    private let onNotice: @Sendable (DownloadRecord, NotificationRule.Kind) -> Void
    /// Downloads passed over for want of room, so the one that then starts says so.
    private var waitedForRoom: Set<Int64> = []
    /// One task per running download, and its transfer once the probe has set it up.
    private var runs: [Int64: Task<Void, Never>] = [:]
    /// Running downloads in the order they started, for choosing who gives up a slot.
    private var started: [Int64] = []
    private var transfers: [Int64: SegmentedDownload] = [:]
    /// The engine's own probe for a download whose size is not known yet, so Pause and Stop
    /// can end it; it runs before `transfers` holds the download.
    private var probes: [Int64: URLSession] = [:]
    /// Being stopped on their own (Pause, Remove): not started again until the change is saved.
    private var halting: Set<Int64> = []
    /// Downloads handed to the background session to start later; the engine leaves them alone
    /// until taken back, so the same bytes are never fetched twice.
    private var lent: Set<Int64> = []
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var stopping = false
    private let rateLimit: RateLimit
    private var online = true
    /// Starts the queue again when the earliest retry wait ends.
    private var wake: Task<Void, Never>?

    /// - Parameter onEvent: problems that do not stop a download but cost resumability, such as
    ///   a checkpoint the store refused, so the app can log them instead of losing them.
    /// - Parameter onNotice: each download as written when it finishes, fails for good, or starts
    ///   once there is room after waiting for it, so the app can notify without watching the
    ///   store (PLAN.md Phase 5); never a pause or a retry wait.
    public init(
        store: Store,
        directory: URL,
        partials: URL,
        options: Options = Options(),
        onProgress: @escaping @Sendable (Progress) -> Void = { _ in },
        onNotice: @escaping @Sendable (DownloadRecord, NotificationRule.Kind) -> Void = { _, _ in },
        onEvent: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.store = store
        self.directory = directory
        self.partials = partials
        self.options = options
        self.rateLimit = RateLimit(bytesPerSecond: options.speedLimit)
        Self.adoptLegacyPartials(from: directory.appending(path: ".partial"), into: partials)
        self.onProgress = onProgress
        self.onEvent = onEvent
        self.onNotice = onNotice
    }

    public nonisolated func partialFile(for downloadID: Int64) -> URL {
        partials.appending(path: "\(downloadID)")
    }

    /// Builds before this one kept partial files in `.partial` inside the visible folder; they
    /// move once, keeping their checkpoints valid. Best effort: a file that cannot move restarts.
    private static func adoptLegacyPartials(from legacy: URL, into partials: URL) {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: legacy.path) else { return }
        try? manager.createDirectory(at: partials, withIntermediateDirectories: true)
        for name in names {
            try? manager.moveItem(at: legacy.appending(path: name), to: partials.appending(path: name))
        }
        try? manager.removeItem(at: legacy)
    }

    /// Download again after a checksum mismatch: the unverified file and its checkpoint are
    /// deleted, so the next run fetches every byte instead of re-checking the same ones.
    public func downloadAgain(_ id: Int64) async throws {
        try await halt(id)
        try removePartial(id)
        try store.replaceSegments([], for: id)
        try store.update(id) {
            $0.state = .queued
            $0.lastError = nil
            $0.receivedBytes = 0
        }
    }

    /// Keep anyway: the owner accepts a file that does not match its checksum. It moves into
    /// `directory` and completes, and `lastError` keeps the mismatch so Ferry never calls it verified.
    @discardableResult
    public func keepUnverified(_ id: Int64) throws -> String {
        guard let record = try store.download(id), record.state == .failed,
              record.lastError?.contains("checksumMismatch") == true else {
            throw DownloadError.checksumNotMismatched
        }
        let placed = try place(partialFile(for: id), preferred: record.fileName ?? FileName.fallback)
        try store.replaceSegments([], for: id)
        try store.update(id) {
            $0.state = .completed
            $0.finishedAt = Date()
            $0.fileName = placed.name
            $0.folder = placed.folder
            $0.folderMissed = placed.missed
        }
        return placed.name
    }

    private nonisolated func removePartial(_ id: Int64) throws {
        do {
            try FileManager.default.removeItem(at: partialFile(for: id))
        } catch CocoaError.fileNoSuchFile {
            // Already gone is the state wanted.
        }
        discardMedia(id)
    }

    /// Everything kept privately for a download: its partial file, and a media link's streams,
    /// progress and chosen format, which would otherwise carry into a new link or a new download
    /// that reuses the id. Best effort: what is left behind is only wasted space.
    public nonisolated func discardPartial(_ id: Int64) {
        try? FileManager.default.removeItem(at: partialFile(for: id))
        discardMedia(id)
    }

    private nonisolated func discardMedia(_ id: Int64) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: partials.path)) ?? []
        // Best effort, as above.
        for name in names where name.hasPrefix("\(id).") { try? FileManager.default.removeItem(at: partials.appending(path: name)) }
    }

    /// Starts downloads until the limit is reached or nothing is runnable; returns at once.
    /// Called again while running, it fills any slot a raised limit opened.
    public func start() {
        guard online else { return }
        stopping = false
        fill()
    }

    /// Waits until nothing is running: the queue is empty, waiting on retries, or stopped.
    public func idle() async {
        guard !runs.isEmpty else { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    /// Cancels every running download after its last checkpoint is saved, and leaves each queued.
    public func stop() async {
        stopping = true
        wake?.cancel()
        wake = nil
        for transfer in transfers.values { transfer.cancel() }
        for session in probes.values { session.invalidateAndCancel() }
        for run in Array(runs.values) { await run.value }
    }

    /// Stops one download, leaves the others running, and applies `update` before anything can
    /// start it again; a download that is not running is only updated.
    public func halt(_ id: Int64, update: (@Sendable (inout DownloadRecord) -> Void)? = nil) async throws {
        try await halt([id], update: update)
    }

    /// Several at once, as Select does. Every one is held out of the queue before any is
    /// cancelled: halted one by one, the slot the first freed went to the next picked download,
    /// which started only to be stopped. Each is updated even when an earlier one fails.
    public func halt(_ ids: [Int64], update: (@Sendable (inout DownloadRecord) -> Void)? = nil) async throws {
        let ids = Set(ids)
        halting.formUnion(ids)
        defer {
            halting.subtract(ids)
            if !stopping { fill() }
        }
        for id in ids {
            transfers[id]?.cancel()
            probes[id]?.invalidateAndCancel()
        }
        for id in ids { await runs[id]?.value }
        guard let update else { return }
        var failure: Error?
        for id in ids {
            // A run past its last byte cannot be cancelled and may finish while this waits;
            // a Pause then turned the saved file back into a download that fetched it again.
            do { try store.update(id) { if $0.state != .completed { update(&$0) } } } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    /// Resume means now: the download runs at once, and when every slot is taken the one that
    /// started last gives up its slot, keeping its bytes, and waits first in Up next. Resuming
    /// otherwise left it behind whatever took its slot when it was paused (found on the phone,
    /// 2026-11-19).
    public func runNow(_ id: Int64, update: @escaping @Sendable (inout DownloadRecord) -> Void) async throws {
        try store.update(id) {
            update(&$0)
            // `active` with no run is what nextRunnable takes first. Run now means now: a
            // start time or a wait for room the owner set earlier no longer applies.
            $0.state = .active
            $0.startAfter = nil
            $0.waitsForRoom = false
        }
        guard online, runs[id] == nil else { return }
        if runs.count >= max(1, options.downloadsAtOnce()), let youngest = started.last(where: { $0 != id }) {
            try await halt(youngest) { $0.state = .queued }
        } else {
            start()
        }
    }

    /// Readies a download set to start later so the background session can fetch it with Ferry
    /// closed: checks the link, makes its file at full size, and saves a checkpoint of empty
    /// ranges, which is what a hand-off needs. Returns nil when it cannot be handed off: not
    /// scheduled, or a server without ranges and a strong validator, since each chunk must be
    /// refused rather than spliced if the file changes before the time.
    public func prepareForLater(_ id: Int64) async throws -> Checkpoint? {
        guard let record = try store.download(id), record.kind == .http, record.state == .queued,
              let after = record.startAfter, after > Date(), let url = URL(string: record.url) else { return nil }
        let file = partialFile(for: id)
        if let saved = try store.checkpoint(for: id), FileManager.default.fileExists(atPath: file.path) { return saved }
        let session = URLSession(configuration: options.configuration)
        defer { session.finishTasksAndInvalidate() }
        let probe = try await Probe.run(url, session: session)
        guard probe.acceptsRanges, let length = probe.length, length > 0, Validator.ifRange(probe.validator) != nil,
              let validator = probe.validator else { return nil }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(file.path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw DownloadError.io(errno: errno) }
        defer { close(fd) }
        guard ftruncate(fd, off_t(length)) == 0 else { throw DownloadError.io(errno: errno) }
        // As many ranges as connections, as a fresh download splits it, so taking it back runs
        // at full width.
        let count = Int64(max(1, min(options.connections, 16)))
        let step = (length + count - 1) / count
        let ranges = stride(from: Int64(0), to: length, by: Int(step)).map {
            Checkpoint.ByteRange(start: $0, end: min($0 + step, length), flushed: $0)
        }
        let checkpoint = Checkpoint(length: length, validator: validator, ranges: ranges)
        try store.saveCheckpoint(checkpoint, for: id)
        try store.update(id) {
            $0.fileName = $0.fileName ?? probe.fileName
            $0.totalBytes = length
        }
        return checkpoint
    }

    public var lentIDs: Set<Int64> { lent }

    private func addActive(since began: Date, for id: Int64) {
        do {
            try store.addActiveSeconds(Date().timeIntervalSince(began), for: id)
        } catch {
            onEvent("active-seconds-failed id=\(id) \(error)")
        }
    }

    /// Lends downloads to the background session; the engine will not start them.
    public func lend(_ ids: Set<Int64>) { lent.formUnion(ids) }

    /// Takes every lent download back, once the session's chunks for it are done or cancelled.
    public func takeBack() {
        lent.removeAll()
        start()
    }

    /// The downloads running now, for a hand-off when the app loses time.
    public var runningIDs: [Int64] { Array(runs.keys) }

    private func fill() {
        guard online, !stopping else { return }
        let limit = max(1, options.downloadsAtOnce())
        while runs.count < limit, let next = nextRunnable(), let id = next.id {
            started.append(id)
            runs[id] = Task { await self.run(next); self.ended(id) }
        }
        // Armed even while others run: armed only when idle, a retry wait or a start time
        // passed unnoticed until the running download ended, hours later for a long one.
        scheduleWake()
        settleIfIdle()
    }

    private func ended(_ id: Int64) {
        runs[id] = nil
        started.removeAll { $0 == id }
        fill()
        settleIfIdle()
    }

    private func settleIfIdle() {
        guard runs.isEmpty else { return }
        let waiters = idleWaiters
        idleWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Whether the device has a route; while it has none the queue holds instead of failing.
    public var isOnline: Bool { online }

    public func setNetworkAvailable(_ available: Bool) async {
        guard available != online else { return }
        online = available
        if available {
            do {
                try store.clearRetryWaits()
            } catch {
                onEvent("clear-retry-waits-failed \(error)")
            }
            start()
        } else {
            // The cut-off download is still the one under way: run's catch keeps it active while
            // `online` is false, so it stays under Downloading and nextRunnable resumes it first.
            await stop()
        }
    }

    private func scheduleWake() {
        wake?.cancel()
        let now = Date()
        let delay: TimeInterval
        if let rows = queueRows() {
            let waits = rows.flatMap { record -> [Date] in
                guard record.kind != .torrent, record.state == .queued else { return [] }
                return [record.retryAt, record.startAfter].compactMap { $0 }.filter { $0 > now }
            }
            guard let next = waits.min() else { return }
            delay = max(0, next.timeIntervalSinceNow)
        } else {
            // Unread, the queue looked empty and nothing would wake it; look again shortly.
            delay = Self.unreadRetry
        }
        wake = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.start()
        }
    }

    /// Which automatic retry this failure is. Counted only in a row without progress, as
    /// `autoRetries` says: a large file on a flaky server that gained ground on every attempt
    /// ran out of retries and failed for good.
    static func retryNumber(previous: Int, progressed: Bool) -> Int {
        progressed ? 1 : previous + 1
    }

    /// Failures that may pass on their own: no route, a refused or dropped connection, a
    /// timeout, a busy or broken server. A 404, a refusal or a checksum mismatch will not.
    static func mayPass(_ error: Error) -> Bool {
        if let error = error as? DownloadError {
            switch error {
            case .httpStatus(408), .httpStatus(429), .httpStatus(500), .httpStatus(502), .httpStatus(503), .httpStatus(504), .shortRead: return true
            default: return false
            }
        }
        if let error = error as? URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
                 .dnsLookupFailed, .timedOut, .dataNotAllowed, .internationalRoamingOff, .callIsActive:
                return true
            default: return false
            }
        }
        return false
    }

    /// Free space less what the running downloads, other than `id`, have still to write. Files
    /// are sparse until written, so those bytes are already spoken for: two that each fit alone
    /// both started, then ran the disk full partway.
    private func freeSpace(besides id: Int64?) -> Int64? {
        guard let volume = options.freeSpace(directory) else { return nil }
        let others = Set(runs.keys).subtracting(id.map { [$0] } ?? [])
        guard !others.isEmpty else { return volume }
        let reserved = (queueRows() ?? []).filter { others.contains($0.id ?? -1) }
            .reduce(Int64(0)) { $0 + max(0, ($1.totalBytes ?? 0) - $1.receivedBytes) }
        return volume - reserved
    }

    static let unreadRetry: TimeInterval = 30

    /// The unfinished rows for scheduling, or nil when the store cannot be read (suspended,
    /// say). The failure is reported: read as an empty queue it stalled the queue silently.
    private func queueRows() -> [DownloadRecord]? {
        do {
            return try store.unfinished()
        } catch {
            onEvent("queue-read-failed \(error)")
            return nil
        }
    }

    private func nextRunnable() -> DownloadRecord? {
        // A download left `active` was interrupted by a kill or an expiry; it resumes first.
        let now = Date()
        // Only unfinished rows, through the state index: Finished can hold tens of thousands.
        let busy = Set(runs.keys).union(halting).union(lent)
        let free = freeSpace(besides: nil)
        let all = (queueRows() ?? []).filter { record in
            guard !busy.contains(record.id ?? -1), record.retryAt.map({ $0 <= now }) ?? true else { return false }
            return record.startAllowed(now: now, freeSpace: free)
        }
        // Web files and media links alike; torrents are the torrent engine's.
        return all.first { $0.kind != .torrent && $0.state == .active } ?? all.first { $0.kind != .torrent && $0.state == .queued }
    }

    private func run(_ record: DownloadRecord) async {
        guard let id = record.id, let url = URL(string: record.url) else { return }
        do {
            try store.update(id) {
                $0.state = .active
                $0.lastError = nil
                $0.serverReply = nil
                $0.attempts += 1
                if $0.startedAt == nil { $0.startedAt = Date() }
            }
            try FileManager.default.createDirectory(at: partialFile(for: id).deletingLastPathComponent(), withIntermediateDirectories: true)
            let fetched: (file: URL, name: String, bytes: Int64)
            if record.kind == .media {
                fetched = try await fetchMedia(record, id: id)
            } else {
                var fileName = record.fileName
                // Probed until the size is known: a name chosen when adding skips only the naming.
                if fileName == nil || record.totalBytes == nil {
                    let session = URLSession(configuration: options.configuration)
                    probes[id] = session
                    defer {
                        probes[id] = nil
                        session.finishTasksAndInvalidate()
                    }
                    // A Pause that came while this run was being set up is honoured before asking.
                    if stopping || halting.contains(id) { throw CancellationError() }
                    let probe: ProbeResult
                    do {
                        probe = try await Probe.run(url, session: session)
                    } catch where stopping || halting.contains(id) {
                        throw CancellationError()
                    }
                    let name = fileName ?? probe.fileName
                    fileName = name
                    try store.update(id) { $0.fileName = name; $0.totalBytes = probe.length }
                }
                let store = self.store
                let onProgress = self.onProgress
                let onEvent = self.onEvent
                let total = try store.download(id)?.totalBytes
                // A file that cannot fit stops before any of it is fetched, not partway through with the
                // disk full. Waiting for room is Phase 3b's stored waitingForSpace state (PLAN.md).
                if let total, let free = freeSpace(besides: id) {
                    let needed = total - ((try? store.checkpoint(for: id)).flatMap { $0 }.map { checkpoint in
                        checkpoint.ranges.reduce(Int64(0)) { $0 + ($1.flushed - $1.start) }
                    } ?? 0)
                    if needed > free {
                        // The owner chose to wait: it stays in Up next, and nextRunnable passes it over
                        // until it fits, now that its size is known.
                        if record.waitsForRoom {
                            try store.update(id) { $0.state = .queued }
                            waitedForRoom.insert(id)
                            onEvent("waiting-for-room id=\(id) needs=\(needed - free)")
                            return
                        }
                        throw DownloadError.notEnoughSpace(needed: needed - free)
                    }
                }
                if waitedForRoom.remove(id) != nil, let started = try store.download(id) {
                    onNotice(started, .startedWithRoom)
                }
                let download = SegmentedDownload(
                    url: url,
                    destination: partialFile(for: id),
                    connections: options.connections,
                    configuration: options.configuration,
                    resume: try store.checkpoint(for: id),
                    checkpointInterval: options.checkpointInterval,
                    userAgent: options.userAgent,
                    retryBaseDelay: options.retryBaseDelay,
                    sha256: record.sha256,
                    rateLimit: rateLimit,
                    progress: { bytes in onProgress(Progress(downloadID: id, receivedBytes: bytes, totalBytes: total)) },
                    checking: { hashed in
                        // The run log times the check from these two notes.
                        if hashed == 0 { onEvent("check-start id=\(id)") }
                        if let total, hashed == total { onEvent("check-end id=\(id)") }
                        onProgress(Progress(downloadID: id, receivedBytes: total ?? hashed, totalBytes: total, checkedBytes: hashed))
                    },
                    checkpoint: { checkpoint in
                        // The download goes on, but a resume would repeat everything since the last
                        // saved checkpoint, so the failure is reported rather than dropped.
                        do {
                            try store.saveCheckpoint(checkpoint, for: id)
                        } catch {
                            onEvent("checkpoint-save-failed id=\(id) \(error)")
                        }
                    }
                )
                transfers[id] = download
                defer { transfers[id] = nil }
                if stopping || halting.contains(id) { download.cancel() }
                // Time fetching counts however the run ends, paused or finished; a lost sum only
                // lowers the speed shown, so a failed write is noted, not thrown.
                let began = Date()
                let stats: DownloadStats
                do {
                    stats = try await download.run()
                    addActive(since: began, for: id)
                } catch {
                    addActive(since: began, for: id)
                    throw error
                }
                fetched = (partialFile(for: id), fileName ?? FileName.fallback, stats.bytes)
            }
            let placed = try place(fetched.file, preferred: fetched.name)
            try store.replaceSegments([], for: id)
            let finished = try store.update(id) {
                $0.state = .completed
                let now = Date()
                $0.finishedAt = now
                $0.fileName = placed.name
                $0.folder = placed.folder
                $0.folderMissed = placed.missed
                $0.receivedBytes = fetched.bytes
                $0.totalBytes = fetched.bytes
                $0.retryAt = nil
                $0.autoRetries = 0
            }
            if let finished { onNotice(finished, .finished) }
        } catch where !online || error is CancellationError {
            // Stopped, or cut off by the route going away, which can surface as a URL error
            // rather than a cancellation: neither is the download's fault, so no retry is spent.
            let state: DownloadRecord.State = online ? .queued : .active
            _ = try? store.update(id) { $0.state = state }
        } catch {
            let delays = options.retryDelays
            let now = try? store.download(id)
            let tries = Self.retryNumber(previous: now?.autoRetries ?? 0,
                                         progressed: (now?.receivedBytes ?? 0) > record.receivedBytes)
            let waits = Self.mayPass(error) && tries <= delays.count
            do {
                let written = try store.update(id) {
                    $0.lastError = String(describing: error)
                    if waits {
                        let delay = delays[tries - 1].components
                        $0.state = .queued
                        $0.autoRetries = tries
                        $0.retryAt = Date().addingTimeInterval(Double(delay.seconds) + Double(delay.attoseconds) / 1e18)
                    } else {
                        $0.state = .failed
                        $0.retryAt = nil
                    }
                }
                if let written, written.state == .failed { onNotice(written, .needsAttention) }
            } catch {
                onEvent("record-failure-failed id=\(id) \(error)")
            }
        }
    }

    /// Moves a finished file into the owner's folder, or into `directory` when there is none or
    /// it cannot take the file; a finished download is never lost to a missing folder.
    private func place(_ source: URL, preferred: String) throws -> (name: String, folder: Data?, missed: Bool) {
        try Self.place(source, preferred: preferred, target: options.saveTarget(), directory: directory, onEvent: onEvent)
    }

    /// The placing rule both engines share: a file or a torrent's folder goes to `target`, or to
    /// `directory` when there is none or it cannot take it, under a numbered name on a clash.
    public nonisolated static func place(_ source: URL, preferred: String, target: SaveTarget, directory: URL,
                                         onEvent: (String) -> Void) throws -> (name: String, folder: Data?, missed: Bool) {
        switch target {
        case .ferry:
            return (try FileName.move(source, preferred: preferred, into: directory), nil, false)
        case .unavailable:
            onEvent("save-folder-unavailable")
            return (try FileName.move(source, preferred: preferred, into: directory), nil, true)
        case let .folder(url, bookmark):
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                return (try FileName.move(source, preferred: preferred, into: url), bookmark, false)
            } catch {
                onEvent("save-folder-failed \(error)")
                return (try FileName.move(source, preferred: preferred, into: directory), nil, true)
            }
        }
    }

    // MARK: - Media links

    /// Where a media link's chosen format is kept until it finishes.
    nonisolated func mediaFormatFile(for id: Int64) -> URL { partials.appending(path: "\(id).format") }
    /// How many of its streams have been fetched whole, so a resume starts at the next.
    nonisolated func mediaDoneFile(for id: Int64) -> URL { partials.appending(path: "\(id).done") }
    /// Named with the stream's extension, which AVFoundation reads the format from.
    nonisolated func mediaStream(_ index: Int, _ stream: MediaStream, for id: Int64) -> URL {
        partials.appending(path: "\(id).s\(index).\(stream.ext)")
    }

    /// The format the owner picked in Add, kept beside the partial files; without it the first
    /// format Ferry offers is fetched.
    public nonisolated func chooseMedia(_ id: Int64, format: String) throws {
        try FileManager.default.createDirectory(at: partials, withIntermediateDirectories: true)
        try Data(format.utf8).write(to: mediaFormatFile(for: id), options: .atomic)
    }

    /// Fetches a media link's streams one after another and joins them; returns the joined file,
    /// its name and size. Each run asks for fresh stream links, and asks once more when a stream
    /// is refused with 403, as an expired link is and as decision 0005 saw on one player variant.
    private func fetchMedia(_ record: DownloadRecord, id: Int64) async throws -> (file: URL, name: String, bytes: Int64) {
        let format = (try? String(contentsOf: mediaFormatFile(for: id), encoding: .utf8)).flatMap { $0.isEmpty ? nil : $0 }
        if stopping || halting.contains(id) { throw CancellationError() }
        let found = try await options.resolveMedia(record.url, format)
        var streams = found.streams
        guard (1...2).contains(streams.count) else { throw DownloadError.mediaUnavailable }
        // A link shared from another app comes without a name; the page's title gives it one.
        var name = record.fileName
        if name == nil {
            let ext = streams.count == 2 ? "mp4" : streams[0].ext
            name = "\(FileName.fromTitle(found.title ?? "Video")).\(ext)"
            try store.update(id) { $0.fileName = name }
        }
        let done = (try? String(contentsOf: mediaDoneFile(for: id), encoding: .utf8)).flatMap { Int($0) } ?? 0
        let known = streams.compactMap(\.bytes)
        let total: Int64? = known.count == streams.count ? known.reduce(0, +) : nil
        if let total {
            if let free = freeSpace(besides: id), total - record.receivedBytes > free {
                throw DownloadError.notEnoughSpace(needed: total - record.receivedBytes - free)
            }
            try store.update(id) { $0.totalBytes = total }
        }
        let store = self.store
        let onProgress = self.onProgress
        let onEvent = self.onEvent
        var before: Int64 = (0..<min(done, streams.count)).reduce(0) { sum, index in
            sum + ((try? FileManager.default.attributesOfItem(atPath: mediaStream(index, streams[index], for: id).path)[.size] as? Int64) ?? 0)
        }
        var refreshed = false
        var index = done
        while index < streams.count {
            let stream = streams[index]
            let configuration = options.configuration.copy() as? URLSessionConfiguration ?? .ephemeral
            var headers = stream.headers
            let userAgent = headers.removeValue(forKey: "User-Agent") ?? options.userAgent
            configuration.httpAdditionalHeaders = headers
            let offset = before
            let download = SegmentedDownload(
                url: stream.url,
                destination: mediaStream(index, stream, for: id),
                connections: options.connections,
                configuration: configuration,
                resume: try store.checkpoint(for: id),
                checkpointInterval: options.checkpointInterval,
                userAgent: userAgent,
                retryBaseDelay: options.retryBaseDelay,
                rateLimit: rateLimit,
                progress: { bytes in onProgress(Progress(downloadID: id, receivedBytes: offset + bytes, totalBytes: total)) },
                checkpoint: { checkpoint in
                    do {
                        try store.saveCheckpoint(checkpoint, for: id)
                    } catch {
                        onEvent("checkpoint-save-failed id=\(id) \(error)")
                    }
                }
            )
            transfers[id] = download
            if stopping || halting.contains(id) { download.cancel() }
            let began = Date()
            let stats: DownloadStats
            do {
                stats = try await download.run()
                addActive(since: began, for: id)
                transfers[id] = nil
            } catch DownloadError.httpStatus(403) where !refreshed {
                // Fresh links for the same format: the bytes already fetched are kept, and the
                // checkpoint's validator still guards that they belong to the same file.
                addActive(since: began, for: id)
                transfers[id] = nil
                refreshed = true
                onEvent("media-refused-refreshing id=\(id) stream=\(index)")
                streams = try await options.resolveMedia(record.url, format).streams
                guard index < streams.count else { throw DownloadError.mediaUnavailable }
                continue
            } catch {
                addActive(since: began, for: id)
                transfers[id] = nil
                throw error
            }
            try store.replaceSegments([], for: id)
            before += stats.bytes
            index += 1
            try Data("\(index)".utf8).write(to: mediaDoneFile(for: id), options: .atomic)
        }
        let ext = streams.count == 2 ? "mp4" : streams[0].ext
        let joined = partials.appending(path: "\(id).joined.\(ext)")
        if streams.count == 2 {
            try await MediaJoin.join(video: mediaStream(0, streams[0], for: id), audio: mediaStream(1, streams[1], for: id), to: joined)
        } else {
            try MediaJoin.single(mediaStream(0, streams[0], for: id))
            try? FileManager.default.removeItem(at: joined)  // best effort: a leftover from a join that failed
            try FileManager.default.moveItem(at: mediaStream(0, streams[0], for: id), to: joined)
        }
        let bytes = (try FileManager.default.attributesOfItem(atPath: joined.path)[.size] as? Int64) ?? before
        // Best effort: what is left is scratch in the private partials folder.
        for (index, stream) in streams.enumerated() { try? FileManager.default.removeItem(at: mediaStream(index, stream, for: id)) }
        try? FileManager.default.removeItem(at: mediaDoneFile(for: id))
        try? FileManager.default.removeItem(at: mediaFormatFile(for: id))
        // Named in Add, or above, from the page's title and the format's extension.
        return (joined, name ?? "Video.\(ext)", bytes)
    }
}

/// What yt-dlp found for a media link: the page's title and the chosen format's streams,
/// video before audio.
public struct MediaFound: Sendable, Equatable {
    public let title: String?
    public let streams: [MediaStream]

    public init(title: String?, streams: [MediaStream]) {
        self.title = title
        self.streams = streams
    }
}

/// One stream of a media link: what yt-dlp gave for the chosen format.
public struct MediaStream: Sendable, Equatable {
    public let url: URL
    public let headers: [String: String]
    public let ext: String
    public let bytes: Int64?

    public init(url: URL, headers: [String: String] = [:], ext: String, bytes: Int64?) {
        self.url = url
        self.headers = headers
        self.ext = ext
        self.bytes = bytes
    }
}
