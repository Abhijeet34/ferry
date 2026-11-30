import CryptoKit
import Foundation
import os

public struct DownloadStats: Sendable {
    /// Bytes on disk at the end, including any resumed from a checkpoint.
    public var bytes: Int64
    /// Bytes a checkpoint already had on disk, so this run did not fetch them.
    public var resumedBytes: Int64
    public var seconds: Double
    public var connections: Int
    /// How many times an idle connection split a slower connection's remaining range.
    public var steals: Int
    /// Ranges retried after a refused or dropped connection.
    public var retries: Int
    /// The connection limit at the end, after any back-off from refusals and resets.
    public var connectionLimit: Int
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
        /// A range waiting to retry does not start before this.
        var notBefore: ContinuousClock.Instant?
        /// Where the current reply ends when the server sent less of the range than asked.
        var servedEnd: Int64?
        /// Whether the current request asked for a paced piece rather than the whole range.
        var paced = false
        /// Its next piece is already paid for from the speed limit's budget.
        var reserved = false

        init(start: Int64, end: Int64, flushed: Int64) {
            self.start = start
            self.end = end
            self.flushed = flushed
        }

        var cursor: Int64 { flushed + Int64(buffer.count) }
        var remaining: Int64 { end - cursor }
    }

    /// A User-Agent in the format Safari on iPhone sends, for servers that refuse clients they
    /// do not recognise; the owner opts in per download because it misstates who is asking.
    public static let browserUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"

    public let url: URL
    public let destination: URL
    public let connections: Int
    private let bufferSize: Int
    private let rateLimit: RateLimit?
    private let minSplit: Int64
    private let configuration: URLSessionConfiguration
    private let resume: Checkpoint?
    private let checkpointInterval: Duration
    private let checkpointHandler: (@Sendable (Checkpoint) -> Void)?
    private let userAgent: String?
    private let maxRetries: Int
    private let retryBaseDelay: Duration
    private let expectedSHA256: String?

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
    private var limit = 1
    private var pending: [Segment] = [] // ranges waiting for a slot or a retry delay
    private var failuresInARow = 0
    /// After a back-off, one more connection is tried each time this long passes with no
    /// refusal, up to `connections`, so one bad moment does not cost the whole download
    /// (spec: grow back while the server keeps up).
    private let regrowAfter: Duration
    private var calmSince: ContinuousClock.Instant?
    private var retries = 0
    private let progressHandler: (@Sendable (Int64) -> Void)?
    private let checkingHandler: (@Sendable (Int64) -> Void)?
    /// Read off the delegate queue by the hash loop, so a Stop also ends a long check.
    private let stopRequested = OSAllocatedUnfairLock(initialState: false)
    /// The probe's session while it waits, so a cancel ends it: a server that took the
    /// connection and never answered held Pause for the whole request timeout.
    private let probing = OSAllocatedUnfairLock<URLSession?>(initialState: nil)

    /// - Parameters:
    ///   - resume: where an earlier run stopped; ignored, and the file restarted, if the server's
    ///     validator or length changed or the partial file is missing.
    ///   - checkpointInterval: the most often `checkpoint` is called while bytes arrive; it is
    ///     always called once more when the run ends, succeeds or not.
    ///   - userAgent: sent on the probe and every range; `browserUserAgent` gets past servers
    ///     that refuse unknown clients.
    ///   - maxRetries: refused or dropped connections in a row, with no bytes between them,
    ///     before the download fails with the last error.
    ///   - sha256: when set, the finished file is hashed and `run()` throws `checksumMismatch`
    ///     unless it matches, compared case-insensitively.
    ///   - checking: bytes hashed so far while the finished file is checked against `sha256`.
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
        userAgent: String? = nil,
        maxRetries: Int = 8,
        retryBaseDelay: Duration = .milliseconds(500),
        regrowAfter: Duration = .seconds(30),
        sha256: String? = nil,
        rateLimit: RateLimit? = nil,
        progress: (@Sendable (_ bytesReceived: Int64) -> Void)? = nil,
        checking: (@Sendable (_ bytesHashed: Int64) -> Void)? = nil,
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
        self.userAgent = userAgent
        self.maxRetries = maxRetries
        self.retryBaseDelay = retryBaseDelay
        self.regrowAfter = regrowAfter
        self.expectedSHA256 = sha256?.lowercased()
        self.rateLimit = rateLimit
        self.progressHandler = progress
        self.checkingHandler = checking
        self.checkpointHandler = checkpoint
    }

    /// Stops every connection; `run()` then throws `CancellationError`.
    public func cancel() {
        stopRequested.withLock { $0 = true }
        probing.withLock { $0 }?.invalidateAndCancel()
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
        if let userAgent {
            config.httpAdditionalHeaders = (config.httpAdditionalHeaders ?? [:]).merging(["User-Agent": userAgent]) { $1 }
        }

        let probeSession = URLSession(configuration: config)
        defer { probeSession.finishTasksAndInvalidate() }
        probing.withLock { $0 = probeSession }
        // A cancel before this point found no session to end; it is honoured here instead.
        if stopRequested.withLock({ $0 }) { throw CancellationError() }
        let probe: ProbeResult
        do {
            probe = try await Probe.run(url, session: probeSession)
        } catch where stopRequested.withLock({ $0 }) {
            throw CancellationError()
        }
        probing.withLock { $0 = nil }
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
                self.limit = probe.acceptsRanges ? self.connections : 1
                if let resumable {
                    self.received = resumable.receivedBytes
                    self.resumedBytes = resumable.receivedBytes
                    for range in resumable.ranges {
                        let segment = Segment(start: range.start, end: range.end, flushed: range.flushed)
                        self.allSegments.append(segment)
                        if range.flushed == range.end {
                            segment.done = true
                        } else {
                            self.pending.append(segment)
                        }
                    }
                    if self.pending.isEmpty { self.finish(nil) } else { self.fillSlots() }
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
                    self.pending.append(segment)
                }
                self.fillSlots()
            }
        }

        if let expectedSHA256 {
            let stop = stopRequested
            let actual = try Self.sha256(of: destination, progress: checkingHandler) {
                stop.withLock { $0 }
            }
            guard actual == expectedSHA256 else {
                throw DownloadError.checksumMismatch(expected: expectedSHA256, actual: actual)
            }
        }

        let elapsed = clock.now - started
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let (bytes, resumed, retries, limit) = await withCheckedContinuation { continuation in
            delegateQueue.addOperation { continuation.resume(returning: (self.received, self.resumedBytes, self.retries, self.limit)) }
        }
        return DownloadStats(
            bytes: bytes, resumedBytes: resumed, seconds: seconds, connections: connections,
            steals: steals, retries: retries, connectionLimit: limit
        )
    }

    /// Hashes in 4 MiB reads, so a multi-gigabyte file never sits in memory; reports the bytes
    /// hashed after each read and throws `CancellationError` once `stopped` turns true.
    static func sha256(of url: URL, progress: (@Sendable (Int64) -> Void)? = nil, stopped: () -> Bool = { false }) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var hashed: Int64 = 0
        progress?(0)
        // Each chunk is autoreleased; without a pool per chunk a 6 GB file held 6 GB of memory and
        // the iPhone killed Ferry partway through the check (measured 2026-11-18: 2 GiB hashed
        // peaked at 2,058 MB, with the pool at 5 MB).
        while try autoreleasepool(invoking: {
            guard let data = try handle.read(upToCount: 4 << 20), !data.isEmpty else { return false }
            if stopped() { throw CancellationError() }
            hasher.update(data: data)
            hashed += Int64(data.count)
            progress?(hashed)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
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
        // Under a speed limit, each request asks for a quarter second's worth and the next waits
        // until the shared budget is back in credit. Suspending a task did not hold the rate:
        // URLSession kept reading the socket and handed over 50 MB at once on resume (measured
        // 2026-11-19), so the only real brake is asking for less.
        var last = segment.end - 1
        if probe.acceptsRanges, let rateLimit, let rate = rateLimit.bytesPerSecond {
            last = min(last, segment.cursor + max(64 << 10, rate / 4) - 1)
            // The piece is paid for before it is asked for, under the budget's lock, so several
            // connections cannot each see credit and all ask at once (25 percent over, measured).
            if !segment.reserved {
                segment.reserved = true
                let wait = rateLimit.spend(Int(last - segment.cursor + 1))
                if wait > .zero {
                    // Back in `pending` with a start time, as a retry waits: a segment held
                    // anywhere else is invisible to the finish check, which then closed the file
                    // with a hole in it (checksum mismatch, 2026-11-19).
                    segment.notBefore = clock.now + wait
                    pending.append(segment)
                    let parts = wait.components
                    DispatchQueue.global().asyncAfter(deadline: .now() + Double(parts.seconds) + Double(parts.attoseconds) / 1e18) { [weak self] in
                        guard let queue = self?.delegateQueue else { return }
                        queue.addOperation { [weak self] in self?.fillSlots() }
                    }
                    return
                }
            }
        }
        segment.reserved = false
        // Every request under a limit counts as paced, the last piece of a range included;
        // only a request made before the limit was set asks for more than it should.
        segment.paced = probe.acceptsRanges && rateLimit?.bytesPerSecond != nil
        var request = URLRequest(url: url)
        if probe.acceptsRanges {
            request.setValue("bytes=\(segment.cursor)-\(last)", forHTTPHeaderField: "Range")
            // If the file changed since the probe, the server answers 200 with the new file
            // instead of 206, and didReceive(response:) refuses it rather than splice two versions.
            if let validator = Validator.ifRange(probe.validator) {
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
                return retryOrFail(segment, error: DownloadError.httpStatus(status), retryAfter: http.flatMap(Self.retryAfter))
            }
            guard Validator.holds(probe.validator, for: http) else {
                completionHandler(.cancel)
                return fail(DownloadError.validatorChanged)
            }
            let contentRange = http?.value(forHTTPHeaderField: "Content-Range")
            guard contentRange?.hasPrefix("bytes \(segment.cursor)-") == true else {
                completionHandler(.cancel)
                return fail(DownloadError.unexpectedContentRange(expectedStart: segment.cursor, got: contentRange))
            }
            segment.servedEnd = contentRange.flatMap(Self.lastByte).map { $0 + 1 }.flatMap { $0 < segment.end ? $0 : nil }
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
            failuresInARow = 0
            progressHandler?(received)
        }
        // A paced piece was paid for when asked for; a request from before the limit pays as
        // its bytes arrive.
        if !segment.paced { _ = rateLimit?.spend(data.count) }
        // A limit set while this request was asking for the whole range: stop it here and ask
        // for the rest in paced pieces, or the whole range would arrive at full speed.
        if rateLimit?.bytesPerSecond != nil, !segment.paced, segment.remaining > 0, probe?.acceptsRanges == true {
            guard flush(segment) else { return }
            segments.removeValue(forKey: dataTask.taskIdentifier)
            segment.task = nil
            segment.servedEnd = nil
            dataTask.cancel()
            checkpoint(force: false)
            pending.append(segment)
            fillSlots()
            return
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
        guard let segment = segments[task.taskIdentifier], !segment.done, segment.task === task else { return }
        if let error {
            return retryOrFail(segment, error: error, retryAfter: nil)
        }
        if probe?.acceptsRanges == false || segment.remaining == 0 {
            guard flush(segment) else { return }
            segment.done = true
            segmentFinished()
        } else if let served = segment.servedEnd, segment.cursor >= served {
            // The server sent all it promised, less than asked: ask for the rest at once, with
            // no back-off, since nothing failed.
            guard flush(segment) else { return }
            segments.removeValue(forKey: task.taskIdentifier)
            segment.task = nil
            segment.servedEnd = nil
            pending.append(segment)
            fillSlots()
        } else {
            retryOrFail(segment, error: DownloadError.shortRead(segmentStart: segment.start), retryAfter: nil)
        }
    }

    /// The last byte in a `Content-Range` such as `bytes 0-1023/4096`.
    static func lastByte(_ contentRange: String) -> Int64? {
        guard let dash = contentRange.firstIndex(of: "-"), let slash = contentRange.firstIndex(of: "/") else { return nil }
        return Int64(contentRange[contentRange.index(after: dash)..<slash])
    }

    // MARK: - Retry and back-off

    /// Whether a failure is worth another attempt, and whether it says the server wants fewer
    /// connections. 403 is in both because CDNs answer too many parallel ranges with it
    /// (decision 0002), and a reset is the same signal from servers that just drop the socket.
    static func classify(_ error: Error) -> (retry: Bool, backOff: Bool) {
        if let error = error as? DownloadError {
            switch error {
            case .httpStatus(403), .httpStatus(429), .httpStatus(503): return (true, true)
            case .httpStatus(500), .httpStatus(502), .httpStatus(504), .httpStatus(408): return (true, false)
            case .shortRead: return (true, true)
            default: return (false, false)
            }
        }
        if let error = error as? URLError {
            switch error.code {
            case .networkConnectionLost, .cannotConnectToHost, .secureConnectionFailed: return (true, true)
            case .timedOut, .notConnectedToInternet, .dnsLookupFailed, .cannotFindHost: return (true, false)
            default: return (false, false)
            }
        }
        return (false, false)
    }

    /// `Retry-After` as seconds or an HTTP date, capped at a minute so a hostile server cannot
    /// park a download for a day.
    static func retryAfter(_ response: HTTPURLResponse) -> Duration? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) else { return nil }
        var seconds: Double?
        if let number = Double(value) {
            seconds = number
        } else {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            seconds = formatter.date(from: value).map { $0.timeIntervalSinceNow }
        }
        guard let seconds else { return nil }
        return .milliseconds(Int64(max(0, min(seconds, 60)) * 1000))
    }

    private func retryOrFail(_ segment: Segment, error: Error, retryAfter: Duration?) {
        let (retry, backOff) = Self.classify(error)
        // A stream without ranges can only restart from zero, which is the caller's decision.
        guard retry, probe?.acceptsRanges == true else { return fail(error) }
        failuresInARow += 1
        guard failuresInARow <= maxRetries else { return fail(error) }
        if let task = segment.task {
            segments.removeValue(forKey: task.taskIdentifier)
            task.cancel()
        }
        segment.task = nil
        // Bytes that arrived before the failure came from a 206 at the right offset; keep them.
        guard flush(segment) else { return }
        if backOff {
            limit = max(1, limit / 2)
            calmSince = clock.now
        }
        retries += 1
        let exponent = min(failuresInARow - 1, 6)
        let backoff = retryBaseDelay * (1 << exponent)
        // Up to 25 percent jitter, so connections refused together do not retry together.
        segment.notBefore = clock.now + (retryAfter ?? backoff * Double.random(in: 1...1.25))
        pending.append(segment)
        fillSlots()
    }

    /// Starts waiting ranges while there are free slots, and wakes itself for the next one whose
    /// retry delay has not passed yet.
    private func regrow() {
        guard limit < connections, let since = calmSince, clock.now - since >= regrowAfter else { return }
        limit += 1
        calmSince = limit < connections ? clock.now : nil
    }

    private func fillSlots() {
        guard continuation != nil else { return }
        regrow()
        let now = clock.now
        var activeCount = segments.values.filter { !$0.done }.count
        while activeCount < limit, let index = pending.firstIndex(where: { ($0.notBefore ?? now) <= now }) {
            let segment = pending.remove(at: index)
            segment.notBefore = nil
            startSegment(segment)
            activeCount += 1
        }
        if activeCount < limit, let next = pending.compactMap(\.notBefore).min() {
            let delay = next - now
            let nanoseconds = UInt64(max(0, delay.components.seconds)) * 1_000_000_000 + UInt64(max(0, delay.components.attoseconds) / 1_000_000_000)
            DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(Int(min(nanoseconds, UInt64(Int.max))))) { [weak self] in
                guard let self else { return }
                self.delegateQueue.addOperation { self.fillSlots() }
            }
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
        // No ranges yet means a stop before any were laid out; saving that would erase the
        // ranges a resume came with.
        guard let checkpointHandler, fd >= 0, let probe, probe.acceptsRanges, !allSegments.isEmpty,
              let validator = probe.validator, let length = probe.length else { return }
        let now = clock.now
        if !force, let lastCheckpoint, now - lastCheckpoint < checkpointInterval { return }
        guard fsync(fd) == 0 else { return }
        lastCheckpoint = now
        let ranges = allSegments.map { Checkpoint.ByteRange(start: $0.start, end: $0.end, flushed: $0.flushed) }
        checkpointHandler(Checkpoint(length: length, validator: validator, ranges: ranges))
    }

    private func segmentFinished() {
        regrow()
        let active = segments.values.filter { !$0.done }
        if !pending.isEmpty {
            fillSlots()
            return
        }
        if active.count < limit, let victim = active.max(by: { $0.remaining < $1.remaining }), victim.remaining >= 2 * minSplit {
            let mid = victim.cursor + victim.remaining / 2
            let tailEnd = victim.end
            victim.end = mid
            steals += 1
            let tail = Segment(start: mid, end: tailEnd, flushed: mid)
            allSegments.append(tail)
            startSegment(tail)
        } else if active.isEmpty && pending.isEmpty {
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
