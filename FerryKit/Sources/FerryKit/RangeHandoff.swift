import Foundation

/// Carries one download's remaining ranges through a background `URLSession` after the
/// continued-processing task expires, as decision 0002 chose: nsurlsessiond keeps an
/// already-started transfer at full speed while the app is suspended.
///
/// Every chunk names its download, offset and validator in `taskDescription`, and every
/// finished chunk is written in place and recorded with `Store.markOnDisk` before the next
/// event, so nothing depends on this object's memory: a relaunch for session events recreates
/// it and finishes the bookkeeping. On return to the foreground `cancelAll()` stops what is
/// left, and the engine resumes from the store.
public final class RangeHandoff: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    // `session` is set once in init; the rest is touched only on the serial delegate queue.
    public static let identifier = "com.halderworks.ferry.handoff"
    private let chunkSize: Int64

    private let store: Store
    private let partialFile: @Sendable (Int64) -> URL
    private let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "ferry.range-handoff"
        return queue
    }()
    private var session: URLSession!
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var eventsCompletion: (@Sendable () -> Void)?
    private let onEvent: @Sendable (String) -> Void
    /// Wraps each delivery's store writes. The app keeps the process awake and the store
    /// resumed through it: a chunk that lands while Ferry still runs in the background was
    /// refused by the suspended store and its bytes lost (simulator, 2026-11-30).
    private let delivering: @Sendable (() -> Void) -> Void
    /// Per download, the end of the time already counted: chunks run side by side, and their
    /// overlap is counted once. Touched only on the delegate queue.
    private var countedUntil: [Int64: Date] = [:]

    /// - Parameter configuration: `.background(withIdentifier: RangeHandoff.identifier)` in the
    ///   app; tests pass a foreground configuration, since the delegate path is the same.
    public init(
        store: Store,
        configuration: URLSessionConfiguration = .background(withIdentifier: RangeHandoff.identifier),
        partialFile: @escaping @Sendable (Int64) -> URL,
        chunkSize: Int64 = 16 << 20,
        onEvent: @escaping @Sendable (String) -> Void = { _ in },
        delivering: @escaping @Sendable (() -> Void) -> Void = { $0() }
    ) {
        self.chunkSize = chunkSize
        self.delivering = delivering
        self.store = store
        self.partialFile = partialFile
        self.onEvent = onEvent
        super.init()
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.httpMaximumConnectionsPerHost = 8
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)
    }

    /// Hands the download's unfinished ranges to the session in chunks; returns how many.
    /// Only a ranged download with a strong validator can be handed off, because each chunk must
    /// be refused rather than spliced if the file changed, and only a strong one can go in
    /// If-Range; a weak-ETag download stays with the engine, which checks every reply's ETag.
    @discardableResult
    /// `earliestBegin` holds every chunk until then, for a download set to start later;
    /// `cellular` false keeps them to Wi-Fi, as the owner's setting asks.
    public func handOff(downloadID: Int64, url: URL, userAgent: String? = nil, earliestBegin: Date? = nil, cellular: Bool = true) throws -> Int {
        guard let checkpoint = try store.checkpoint(for: downloadID),
              let validator = Validator.ifRange(checkpoint.validator) else { return 0 }
        var count = 0
        for range in checkpoint.ranges where range.flushed < range.end {
            var offset = range.flushed
            while offset < range.end {
                let end = min(offset + chunkSize, range.end)
                var request = URLRequest(url: url)
                request.setValue("bytes=\(offset)-\(end - 1)", forHTTPHeaderField: "Range")
                request.setValue(validator, forHTTPHeaderField: "If-Range")
                if let userAgent { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
                request.allowsCellularAccess = cellular
                let task = session.downloadTask(with: request)
                if let earliestBegin { task.earliestBeginDate = earliestBegin }
                task.taskDescription = Chunk(downloadID: downloadID, start: offset, end: end).description
                task.resume()
                offset = end
                count += 1
            }
        }
        onEvent("handoff id=\(downloadID) chunks=\(count) remaining=\(checkpoint.length - checkpoint.receivedBytes)"
            + (earliestBegin.map { " after=\($0.formatted(.iso8601))" } ?? ""))
        return count
    }

    /// Cancels the chunks that have not received a byte and returns how many are still
    /// transferring. nsurlsessiond runs every chunk at once (64 measured on the iPhone 13), so
    /// cancelling them all on return threw away minutes of progress; a chunk that never
    /// started costs nothing to cancel, and the rest are left to finish.
    @discardableResult
    public func cancelUnstarted() async -> Int {
        let tasks = await session.allTasks.filter { $0.state == .running || $0.state == .suspended }
        let unstarted = tasks.filter { $0.countOfBytesReceived == 0 }
        unstarted.forEach { $0.cancel() }
        onEvent("handoff-kept \(tasks.count - unstarted.count) cancelled-unstarted \(unstarted.count)")
        return tasks.count - unstarted.count
    }

    /// Each chunk's start time, for tests: iOS honours it only on a background session.
    func beginDates() async -> [Date?] {
        await session.allTasks.map(\.earliestBeginDate)
    }

    /// Cancels every chunk still in flight; finished chunks are already in the store.
    public func cancelAll() async {
        let tasks = await session.allTasks
        tasks.forEach { $0.cancel() }
        onEvent("handoff-cancelled tasks=\(tasks.count)")
        await idle()
    }

    /// One line on the session's chunks, for the event log: how many in each state, bytes
    /// received across them, and the first error or HTTP status seen.
    public func snapshot() async -> String {
        let tasks = await session.allTasks
        var states: [String: Int] = [:]
        for task in tasks {
            let name = switch task.state {
            case .running: "running"
            case .suspended: "suspended"
            case .canceling: "canceling"
            case .completed: "completed"
            @unknown default: "unknown"
            }
            states[name, default: 0] += 1
        }
        let received = tasks.reduce(Int64(0)) { $0 + $1.countOfBytesReceived }
        let firstError = tasks.compactMap { $0.error?.localizedDescription }.first ?? "none"
        let status = tasks.compactMap { ($0.response as? HTTPURLResponse)?.statusCode }.first.map(String.init) ?? "none"
        let detail = states.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        return "handoff-snapshot tasks=\(tasks.count) \(detail) received=\(received) status=\(status) error=\(firstError)"
    }

    /// Returns once no chunk is in flight.
    public func idle() async {
        await withCheckedContinuation { continuation in
            delegateQueue.addOperation {
                self.idleWaiters.append(continuation)
                // Checked after joining, so a chunk finishing in between cannot strand the waiter.
                self.resumeWaitersIfIdle()
            }
        }
    }

    /// Keeps the system's completion handler from a relaunch for session events, and calls it
    /// once every event is handled.
    public func setEventsCompletion(_ completion: @escaping @Sendable () -> Void) {
        delegateQueue.addOperation { self.eventsCompletion = completion }
    }

    private func resumeWaitersIfIdle() {
        session.getAllTasks { tasks in
            guard !tasks.contains(where: { $0.state == .running || $0.state == .suspended }) else { return }
            self.delegateQueue.addOperation {
                let waiters = self.idleWaiters
                self.idleWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }
    }

    // MARK: - Delegate queue

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The temporary file is deleted when this method returns, so it is consumed here.
        defer { try? FileManager.default.removeItem(at: location) }
        guard let chunk = downloadTask.taskDescription.flatMap(Chunk.init) else { return }
        let http = downloadTask.response as? HTTPURLResponse
        // 200 means If-Range failed: the file changed, and the engine restarts it on resume.
        guard http?.statusCode == 206,
              http?.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes \(chunk.start)-\(chunk.end - 1)/") == true
        else {
            onEvent("handoff-refused \(chunk) status=\(http?.statusCode ?? -1)")
            return
        }
        delivering {
            do {
                try Self.write(location, into: partialFile(chunk.downloadID), at: chunk.start, length: chunk.end - chunk.start)
                try store.markOnDisk(chunk.start, chunk.end, for: chunk.downloadID)
                onEvent("handoff-chunk \(chunk)")
            } catch {
                onEvent("handoff-write-failed \(chunk) \(error)")
            }
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, (error as? URLError)?.code != .cancelled {
            onEvent("handoff-error \(task.taskDescription ?? "?") \(error.localizedDescription)")
        }
        resumeWaitersIfIdle()
    }

    /// Time this chunk spent fetching, from its first request to its last byte, so a chunk held
    /// for its start time does not count the wait.
    public func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let chunk = task.taskDescription.flatMap(Chunk.init),
              let start = metrics.transactionMetrics.compactMap(\.fetchStartDate).min(),
              let end = metrics.transactionMetrics.compactMap(\.responseEndDate).max(), end > start else { return }
        let from = max(start, countedUntil[chunk.downloadID] ?? start)
        countedUntil[chunk.downloadID] = max(end, countedUntil[chunk.downloadID] ?? end)
        guard end > from else { return }
        delivering {
            do {
                try store.addActiveSeconds(end.timeIntervalSince(from), for: chunk.downloadID)
            } catch {
                onEvent("handoff-active-failed \(chunk) \(error)")
            }
        }
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        onEvent("handoff-finish-events")
        // Delegate methods run on delegateQueue, where eventsCompletion lives.
        let completion = eventsCompletion
        eventsCompletion = nil
        completion?()
    }

    /// Copies a chunk to its offset with pwrite, then fsyncs before the caller records it.
    static func write(_ chunk: URL, into file: URL, at offset: Int64, length: Int64) throws {
        let input = try FileHandle(forReadingFrom: chunk)
        defer { try? input.close() }
        let fd = open(file.path, O_WRONLY)
        guard fd >= 0 else { throw DownloadError.io(errno: errno) }
        defer { close(fd) }
        var position = offset
        // One pool per chunk, so a large chunk is never held in memory whole (see SegmentedDownload.sha256).
        while try autoreleasepool(invoking: {
            guard let data = try input.read(upToCount: 1 << 20), !data.isEmpty else { return false }
            try data.withUnsafeBytes { raw in
                var pointer = raw.baseAddress!
                var left = raw.count
                while left > 0 {
                    let written = pwrite(fd, pointer, left, off_t(position))
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw DownloadError.io(errno: errno)
                    }
                    left -= written
                    position += Int64(written)
                    pointer = pointer.advanced(by: written)
                }
            }
            return true
        }) {}
        guard position - offset == length else { throw DownloadError.shortRead(segmentStart: offset) }
        guard fsync(fd) == 0 else { throw DownloadError.io(errno: errno) }
    }

    struct Chunk: CustomStringConvertible, LosslessStringConvertible {
        let downloadID: Int64
        let start: Int64
        let end: Int64

        init(downloadID: Int64, start: Int64, end: Int64) {
            self.downloadID = downloadID
            self.start = start
            self.end = end
        }

        init?(_ description: String) {
            let parts = description.split(separator: ":").compactMap { Int64($0) }
            guard parts.count == 3, parts[1] < parts[2] else { return nil }
            self.init(downloadID: parts[0], start: parts[1], end: parts[2])
        }

        var description: String { "\(downloadID):\(start):\(end)" }
    }
}
