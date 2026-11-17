import Foundation

public struct DownloadStats: Sendable {
    /// Bytes on disk at the end, including any resumed from a checkpoint.
    public var bytes: Int64
    /// Bytes a checkpoint already had on disk, so this run did not fetch them.
    public var resumedBytes: Int64
    public var seconds: Double
    public var connections: Int
    /// How many times an idle connection split a slower connection's remaining range.
    public var steals: Int
}

/// What a download needs to continue after the process dies: the file it was writing and how
/// much of each range is on disk. Resume is refused unless the server still reports the same
/// validator and length, so two versions of a file are never spliced together.
public struct Checkpoint: Sendable, Equatable, Codable {
    public struct ByteRange: Sendable, Equatable, Codable {
        public var start: Int64
        /// Exclusive.
        public var end: Int64
        /// Absolute offset known to be on disk.
        public var flushed: Int64

        public init(start: Int64, end: Int64, flushed: Int64) {
            self.start = start
            self.end = end
            self.flushed = flushed
        }
    }

    public var length: Int64
    public var validator: String
    public var ranges: [ByteRange]

    public init(length: Int64, validator: String, ranges: [ByteRange]) {
        self.length = length
        self.validator = validator
        self.ranges = ranges
    }

    public var receivedBytes: Int64 { ranges.reduce(0) { $0 + ($1.flushed - $1.start) } }
}

/// Downloads one URL over several ranged connections into a preallocated file, resuming from a
/// checkpoint when the server still serves the same file.
public final class SegmentedDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    // Every mutable field below is touched only on `delegateQueue`, which is serial; that is the
    // whole synchronisation story, and why the class can be @unchecked Sendable.
    private final class Segment {
        let start: Int64
        var end: Int64 // exclusive; shrinks when another connection steals the tail
        var flushed: Int64 // absolute offset written to disk
        var buffer = Data()
        var task: URLSessionDataTask?
        var done = false

        init(start: Int64, end: Int64, flushed: Int64) {
            self.start = start
            self.end = end
            self.flushed = flushed
        }

        var cursor: Int64 { flushed + Int64(buffer.count) }
        var remaining: Int64 { end - cursor }
    }

    public let url: URL
    public let destination: URL
    public let connections: Int
    private let bufferSize: Int
    private let minSplit: Int64
    private let configuration: URLSessionConfiguration
    private let resume: Checkpoint?
    private let checkpointInterval: Duration
    private let checkpointHandler: (@Sendable (Checkpoint) -> Void)?

    private let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "ferry.segmented-download"
        return queue
    }()
    private let clock = ContinuousClock()
    private var session: URLSession?
    private var probe: ProbeResult?
    private var fd: Int32 = -1
    private var segments: [Int: Segment] = [:] // keyed by URLSessionTask.taskIdentifier
    private var allSegments: [Segment] = [] // every range, including finished ones, for checkpoints
    private var steals = 0
    private var continuation: CheckedContinuation<Void, Error>?
    private var received: Int64 = 0
    private var resumedBytes: Int64 = 0
    private var lastCheckpoint: ContinuousClock.Instant?
    private var cancelled = false
    private let progressHandler: (@Sendable (Int64) -> Void)?

    /// - Parameters:
    ///   - resume: where an earlier run stopped; ignored, and the file restarted, if the server's
    ///     validator or length changed or the partial file is missing.
    ///   - checkpointInterval: the most often `checkpoint` is called while bytes arrive; it is
    ///     always called once more when the run ends, succeeds or not.
    ///   - checkpoint: receives the on-disk state after an fsync, for the caller to persist.
    public init(
        url: URL,
        destination: URL,
        connections: Int = 8,
        bufferSize: Int = 1 << 20,
        minSplit: Int64 = 4 << 20,
        configuration: URLSessionConfiguration = .ephemeral,
        resume: Checkpoint? = nil,
        checkpointInterval: Duration = .seconds(1),
        progress: (@Sendable (_ bytesReceived: Int64) -> Void)? = nil,
        checkpoint: (@Sendable (Checkpoint) -> Void)? = nil
    ) {
        self.url = url
        self.destination = destination
        self.connections = max(1, min(connections, 16))
        self.bufferSize = bufferSize
        self.minSplit = minSplit
        self.configuration = configuration
        self.resume = resume
        self.checkpointInterval = checkpointInterval
        self.progressHandler = progress
        self.checkpointHandler = checkpoint
    }

    /// Stops every connection; `run()` then throws `CancellationError`.
    public func cancel() {
        delegateQueue.addOperation {
            // A cancel that lands before run() has set up is remembered, not lost.
            self.cancelled = true
            self.finish(CancellationError())
        }
    }

    public func run() async throws -> DownloadStats {
        let started = clock.now
        let config = configuration.copy() as! URLSessionConfiguration
        // URLSession caps parallel connections per host at 6 by default on macOS, which would
        // silently serialise segments 7 and up.
        config.httpMaximumConnectionsPerHost = connections
        config.requestCachePolicy = .reloadIgnoringLocalCacheData

        let probeSession = URLSession(configuration: config)
        defer { probeSession.finishTasksAndInvalidate() }
        let probe = try await Probe.run(url, session: probeSession)
        // A server that sends neither ranges nor a length (chunked encoding) can still be read
        // to the end on one connection; only a ranged download needs the length up front.
        if probe.length == nil && probe.acceptsRanges { throw DownloadError.unknownLength }
        let length = probe.length ?? Int64.max

        let resumable = resume.flatMap { Self.canResume($0, probe: probe, destination: destination) ? $0 : nil }
        let fd = open(destination.path, resumable == nil ? O_RDWR | O_CREAT | O_TRUNC : O_RDWR, 0o644)
        guard fd >= 0 else { throw DownloadError.io(errno: errno) }
        // simplified: ftruncate makes a sparse file; F_PREALLOCATE would reserve blocks up front
        // so a full disk fails at start instead of mid-download.
        guard resumable != nil || probe.length == nil || ftruncate(fd, off_t(length)) == 0 else {
            let code = errno
            close(fd)
            throw DownloadError.io(errno: code)
        }

        let session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            delegateQueue.addOperation {
                self.session = session
                self.probe = probe
                self.fd = fd
                self.continuation = continuation
                if self.cancelled {
                    self.finish(CancellationError())
                    return
                }
                if let resumable {
                    self.received = resumable.receivedBytes
                    self.resumedBytes = resumable.receivedBytes
                    for range in resumable.ranges {
                        let segment = Segment(start: range.start, end: range.end, flushed: range.flushed)
                        self.allSegments.append(segment)
                        if range.flushed == range.end {
                            segment.done = true
                        } else {
                            self.startSegment(segment)
                        }
                    }
                    if self.segments.isEmpty { self.finish(nil) }
                    return
                }
                if length == 0 {
                    self.finish(nil)
                    return
                }
                let count = probe.acceptsRanges ? Int(min(Int64(self.connections), max(1, length / self.minSplit))) : 1
                let size = length / Int64(count)
                for index in 0..<count {
                    let start = Int64(index) * size
                    let end = index == count - 1 ? length : start + size
                    let segment = Segment(start: start, end: end, flushed: start)
                    self.allSegments.append(segment)
                    self.startSegment(segment)
                }
            }
        }

        let elapsed = clock.now - started
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let (bytes, resumed) = await withCheckedContinuation { continuation in
            delegateQueue.addOperation { continuation.resume(returning: (self.received, self.resumedBytes)) }
        }
        return DownloadStats(bytes: bytes, resumedBytes: resumed, seconds: seconds, connections: connections, steals: steals)
    }

    static func canResume(_ checkpoint: Checkpoint, probe: ProbeResult, destination: URL) -> Bool {
        guard probe.acceptsRanges, probe.validator == checkpoint.validator, probe.length == checkpoint.length,
              !checkpoint.ranges.isEmpty,
              checkpoint.ranges.allSatisfy({ $0.start <= $0.flushed && $0.flushed <= $0.end && $0.end <= checkpoint.length }),
              let size = try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int64,
              size == checkpoint.length
        else { return false }
        return true
    }

    // MARK: - Delegate-queue only

    private func startSegment(_ segment: Segment) {
        guard let session, let probe else { return }
        var request = URLRequest(url: url)
        if probe.acceptsRanges {
            request.setValue("bytes=\(segment.cursor)-\(segment.end - 1)", forHTTPHeaderField: "Range")
            // If the file changed since the probe, the server answers 200 with the new file
            // instead of 206, and didReceive(response:) refuses it rather than splice two versions.
            if let validator = probe.validator {
                request.setValue(validator, forHTTPHeaderField: "If-Range")
            }
        }
        let task = session.dataTask(with: request)
        segment.task = task
        segments[task.taskIdentifier] = segment
        task.resume()
    }

    public func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let segment = segments[dataTask.taskIdentifier], let probe else {
            completionHandler(.cancel)
            return
        }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? -1
        if probe.acceptsRanges {
            if status == 200 {
                completionHandler(.cancel)
                return fail(DownloadError.validatorChanged)
            }
            guard status == 206 else {
                completionHandler(.cancel)
                return fail(DownloadError.httpStatus(status))
            }
            let contentRange = http?.value(forHTTPHeaderField: "Content-Range")
            guard contentRange?.hasPrefix("bytes \(segment.cursor)-") == true else {
                completionHandler(.cancel)
                return fail(DownloadError.unexpectedContentRange(expectedStart: segment.cursor, got: contentRange))
            }
        } else if status != 200 {
            completionHandler(.cancel)
            return fail(DownloadError.httpStatus(status))
        }
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let segment = segments[dataTask.taskIdentifier], !segment.done, continuation != nil else { return }
        // A segment whose tail was stolen keeps receiving bytes up to its original end; clip them.
        let take = Int(min(Int64(data.count), segment.remaining))
        if take > 0 {
            segment.buffer.append(data.prefix(take))
            received += Int64(take)
            progressHandler?(received)
        }
        if segment.remaining == 0 {
            guard flush(segment) else { return }
            segment.done = true
            dataTask.cancel()
            checkpoint(force: false)
            segmentFinished()
        } else if segment.buffer.count >= bufferSize {
            guard flush(segment) else { return }
            checkpoint(force: false)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let segment = segments[task.taskIdentifier], !segment.done else { return }
        if let error {
            return fail(error)
        }
        if probe?.acceptsRanges == false || segment.remaining == 0 {
            guard flush(segment) else { return }
            segment.done = true
            segmentFinished()
        } else {
            fail(DownloadError.shortRead(segmentStart: segment.start))
        }
    }

    /// Writes the segment's buffer at its absolute offset; pwrite needs no shared file position,
    /// so segments never race on a seek.
    private func flush(_ segment: Segment) -> Bool {
        var offset = segment.flushed
        var writeErrno: Int32 = 0
        segment.buffer.withUnsafeBytes { raw in
            var pointer = raw.baseAddress
            var left = raw.count
            while left > 0, let base = pointer {
                let written = pwrite(fd, base, left, off_t(offset))
                if written < 0 {
                    if errno == EINTR { continue }
                    writeErrno = errno
                    return
                }
                left -= written
                offset += Int64(written)
                pointer = base.advanced(by: written)
            }
        }
        guard writeErrno == 0 else {
            fail(DownloadError.io(errno: writeErrno))
            return false
        }
        segment.flushed = offset
        segment.buffer.removeAll(keepingCapacity: true)
        return true
    }

    /// Hands the caller the on-disk state, at most once per `checkpointInterval` unless forced.
    /// The fsync comes first, so a recorded offset never points past bytes a crash could lose.
    private func checkpoint(force: Bool) {
        guard let checkpointHandler, fd >= 0, let probe, probe.acceptsRanges,
              let validator = probe.validator, let length = probe.length else { return }
        let now = clock.now
        if !force, let lastCheckpoint, now - lastCheckpoint < checkpointInterval { return }
        guard fsync(fd) == 0 else { return }
        lastCheckpoint = now
        let ranges = allSegments.map { Checkpoint.ByteRange(start: $0.start, end: $0.end, flushed: $0.flushed) }
        checkpointHandler(Checkpoint(length: length, validator: validator, ranges: ranges))
    }

    private func segmentFinished() {
        let active = segments.values.filter { !$0.done }
        if let victim = active.max(by: { $0.remaining < $1.remaining }), victim.remaining >= 2 * minSplit {
            let mid = victim.cursor + victim.remaining / 2
            let tailEnd = victim.end
            victim.end = mid
            steals += 1
            let tail = Segment(start: mid, end: tailEnd, flushed: mid)
            allSegments.append(tail)
            startSegment(tail)
        } else if active.isEmpty {
            finish(nil)
        }
    }

    private func fail(_ error: Error) {
        finish(error)
    }

    private func finish(_ error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        session?.invalidateAndCancel()
        // Buffered bytes are written before the last checkpoint, so a pause or a failure
        // resumes from everything already received, not from the last full buffer.
        if fd >= 0 {
            for segment in allSegments where !segment.done && !segment.buffer.isEmpty {
                _ = flush(segment)
            }
        }
        checkpoint(force: true)
        var result = error
        if result == nil, fd >= 0, fsync(fd) != 0 {
            result = DownloadError.io(errno: errno)
        }
        if fd >= 0 { close(fd) }
        fd = -1
        if let result {
            continuation.resume(throwing: result)
        } else {
            continuation.resume()
        }
    }
}
