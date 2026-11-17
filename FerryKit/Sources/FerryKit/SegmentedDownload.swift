import Foundation

public struct DownloadStats: Sendable {
    public var bytes: Int64
    public var seconds: Double
    public var connections: Int
    /// How many times an idle connection split a slower connection's remaining range.
    public var steals: Int
}

/// Downloads one URL over several ranged connections into a preallocated file.
///
/// Phase 0 spike scope: no retry, no persistence of committed offsets, foreground session only.
/// Those arrive in Phase 2; the write path, the range checks and work stealing are what this proves.
public final class SegmentedDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    // Every mutable field below is touched only on `delegateQueue`, which is serial; that is the
    // whole synchronisation story, and why the class can be @unchecked Sendable.
    private final class Segment {
        let id: Int
        let start: Int64
        var end: Int64 // exclusive; shrinks when another connection steals the tail
        var flushed: Int64 // absolute offset written to disk
        var buffer = Data()
        var task: URLSessionDataTask?
        var done = false

        init(id: Int, start: Int64, end: Int64) {
            self.id = id
            self.start = start
            self.end = end
            self.flushed = start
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

    private let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "ferry.segmented-download"
        return queue
    }()
    private var session: URLSession?
    private var probe: ProbeResult?
    private var fd: Int32 = -1
    private var segments: [Int: Segment] = [:] // keyed by URLSessionTask.taskIdentifier
    private var nextSegmentID = 0
    private var steals = 0
    private var continuation: CheckedContinuation<Void, Error>?
    private var received: Int64 = 0
    private var cancelled = false
    private let progressHandler: (@Sendable (Int64) -> Void)?

    public init(
        url: URL,
        destination: URL,
        connections: Int = 8,
        bufferSize: Int = 1 << 20,
        minSplit: Int64 = 4 << 20,
        configuration: URLSessionConfiguration = .ephemeral,
        progress: (@Sendable (_ bytesReceived: Int64) -> Void)? = nil
    ) {
        self.url = url
        self.destination = destination
        self.connections = max(1, min(connections, 16))
        self.bufferSize = bufferSize
        self.minSplit = minSplit
        self.configuration = configuration
        self.progressHandler = progress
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
        let clock = ContinuousClock()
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

        let fd = open(destination.path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw DownloadError.io(errno: errno) }
        // simplified: ftruncate makes a sparse file; F_PREALLOCATE would reserve blocks up front
        // so a full disk fails at start instead of mid-download.
        guard probe.length == nil || ftruncate(fd, off_t(length)) == 0 else {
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
                if length == 0 {
                    self.finish(nil)
                    return
                }
                let count = probe.acceptsRanges ? Int(min(Int64(self.connections), max(1, length / self.minSplit))) : 1
                let size = length / Int64(count)
                for index in 0..<count {
                    let start = Int64(index) * size
                    let end = index == count - 1 ? length : start + size
                    self.startSegment(start: start, end: end)
                }
            }
        }

        let elapsed = clock.now - started
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let bytes = await withCheckedContinuation { continuation in
            delegateQueue.addOperation { continuation.resume(returning: self.received) }
        }
        return DownloadStats(bytes: bytes, seconds: seconds, connections: connections, steals: steals)
    }

    // MARK: - Delegate-queue only

    private func startSegment(start: Int64, end: Int64) {
        guard let session, let probe else { return }
        let segment = Segment(id: nextSegmentID, start: start, end: end)
        nextSegmentID += 1
        var request = URLRequest(url: url)
        if probe.acceptsRanges {
            request.setValue("bytes=\(start)-\(end - 1)", forHTTPHeaderField: "Range")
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
        guard let segment = segments[dataTask.taskIdentifier], !segment.done else { return }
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
            segmentFinished()
        } else if segment.buffer.count >= bufferSize {
            _ = flush(segment)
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

    private func segmentFinished() {
        let active = segments.values.filter { !$0.done }
        if let victim = active.max(by: { $0.remaining < $1.remaining }), victim.remaining >= 2 * minSplit {
            let mid = victim.cursor + victim.remaining / 2
            let tailEnd = victim.end
            victim.end = mid
            steals += 1
            startSegment(start: mid, end: tailEnd)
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
        if error == nil {
            if fsync(fd) != 0 {
                let code = errno
                close(fd)
                session?.invalidateAndCancel()
                continuation.resume(throwing: DownloadError.io(errno: code))
                return
            }
        }
        close(fd)
        fd = -1
        // Invalidating breaks the session's strong reference to this delegate.
        session?.invalidateAndCancel()
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }
}
