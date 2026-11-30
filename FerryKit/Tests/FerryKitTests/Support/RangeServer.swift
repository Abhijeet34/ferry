import Foundation
import Network

/// A minimal HTTP/1.1 file server on 127.0.0.1 for engine tests: honours `Range` and `If-Range`,
/// can ignore ranges, and can throttle each connection so parallelism is measurable on loopback.
final class RangeServer: @unchecked Sendable {
    struct Options {
        var supportsRanges = true
        var etag = "\"v1\""
        /// Per-connection send rate; nil sends as fast as the socket accepts.
        var bytesPerSecond: Int?
        /// Divides the rate of the request that starts at byte 0, so other connections finish
        /// first and must steal its tail.
        var slowFirstSegmentDivisor = 1
        /// When set, every request after the first sees this ETag, as if the file changed after the probe.
        var etagAfterFirstRequest: String?
        /// Sent verbatim as the `Content-Disposition` header.
        var contentDisposition: String?
        var contentType = "application/octet-stream"
        /// False omits `Content-Length`, so the body ends when the connection closes.
        var sendsLength = true
        /// Requests beyond this many open bodies get `overLimitStatus` and no body, as servers
        /// that cap connections per client do.
        var maxConcurrent: Int?
        var overLimitStatus = 429
        /// Sent with `overLimitStatus` and with `statusAfterProbe`.
        var retryAfter: String?
        /// The next `drops` bodies are cut off after this many bytes, as a reset connection is.
        var dropAfterBytes: Int?
        var drops = 0
        /// Every request after the first (the probe) answers this status with no body.
        var statusAfterProbe: Int?
        /// Requests beyond this many open bodies get no answer at all, as transfers a system
        /// has deferred look to the client.
        var stallBeyond: Int?
        /// The first this many requests, the probe included, answer 503 with no body, as a
        /// server that is briefly down does.
        var unavailableFirst = 0
        /// The first request, the probe, is answered only after this many seconds, as a slow
        /// server's is, so a test knows the engine is inside its probe.
        var firstAnswerDelay: Double = 0
        /// Each 206 carries at most this many bytes, as CDNs that cap a range reply do; RFC 9110
        /// section 14.4 allows a subset of the range asked for.
        var partialCap: Int64?
    }

    private var delayedFirst = false

    /// What the server saw, for tests to assert on.
    struct Seen {
        var requests = 0
        var rejected = 0
        var peakConcurrent = 0
        var openBodies = 0
        var userAgents: Set<String> = []
    }

    let file: URL
    let size: Int64
    var options: Options
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ferry.test.range-server", attributes: .concurrent)
    fileprivate let lock = NSLock()
    private var requests = 0
    private var active = 0
    private var seenState = Seen()
    var seen: Seen {
        lock.lock()
        defer { lock.unlock() }
        var copy = seenState
        copy.openBodies = active
        return copy
    }

    init(file: URL, options: Options = Options()) throws {
        self.file = file
        self.size = Int64(try FileManager.default.attributesOfItem(atPath: file.path)[.size] as! UInt64)
        self.options = options
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    /// Starts listening and returns the base URL of the served file.
    func start() async throws -> URL {
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = Resumed()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    if resumed.once() { continuation.resume(returning: listener.port!.rawValue) }
                case .failed(let error):
                    if resumed.once() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
            listener.start(queue: queue)
        }
        return URL(string: "http://127.0.0.1:\(port)/file.bin")!
    }

    func stop() {
        listener.cancel()
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        readHead(connection, accumulated: Data())
    }

    private func readHead(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [self] data, _, isComplete, error in
            var head = accumulated
            if let data { head.append(data) }
            if let end = head.range(of: Data("\r\n\r\n".utf8)) {
                let text = String(decoding: head[..<end.lowerBound], as: UTF8.self)
                lock.lock()
                let delay = !delayedFirst && options.firstAnswerDelay > 0
                delayedFirst = true
                lock.unlock()
                if delay {
                    DispatchQueue.global().asyncAfter(deadline: .now() + options.firstAnswerDelay) { self.respond(connection, head: text) }
                } else {
                    respond(connection, head: text)
                }
            } else if error != nil || isComplete || head.count > 64 * 1024 {
                connection.cancel()
            } else {
                readHead(connection, accumulated: head)
            }
        }
    }

    private func respond(_ connection: NWConnection, head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let method = lines.first?.split(separator: " ").first.map(String.init) ?? ""
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }

        lock.lock()
        requests += 1
        seenState.requests = requests
        if let agent = headers["user-agent"] { seenState.userAgents.insert(agent) }
        let etag = requests > 1 ? (options.etagAfterFirstRequest ?? options.etag) : options.etag
        var refusal: Int?
        if requests <= options.unavailableFirst {
            refusal = 503
        } else if requests > 1, let status = options.statusAfterProbe {
            refusal = status
        } else if let cap = options.maxConcurrent, active >= cap {
            refusal = options.overLimitStatus
        }
        if refusal != nil { seenState.rejected += 1 }
        let stall = refusal == nil && requests > 1 && options.stallBeyond.map { active >= $0 } == true
        // Admission and counting happen under one lock: two requests arriving together must not
        // both pass the cap before either is counted. The slot is released if no body follows.
        let admitted = refusal == nil && !stall && method != "HEAD"
        if admitted {
            active += 1
            seenState.peakConcurrent = max(seenState.peakConcurrent, active)
        }
        lock.unlock()
        if stall { return }
        if let refusal {
            var header = "HTTP/1.1 \(refusal) Refused\r\nContent-Length: 0\r\nConnection: close\r\n"
            if let retryAfter = options.retryAfter { header += "Retry-After: \(retryAfter)\r\n" }
            send(connection, header: header + "\r\n")
            return
        }

        var start: Int64 = 0
        var end: Int64 = size - 1
        var partial = false
        // RFC 9110 section 13.1.5: If-Range compares strongly, so a weak tag never holds and
        // the whole file is sent, as a strict server does.
        let ifRangeHolds = headers["if-range"].map { !$0.hasPrefix("W/") && $0 == etag } ?? true
        if options.supportsRanges, ifRangeHolds, let range = headers["range"], range.hasPrefix("bytes=") {
            let bounds = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2, let lower = Int64(bounds[0]) {
                start = lower
                end = Int64(bounds[1]).map { min($0, size - 1) } ?? size - 1
                if let cap = options.partialCap { end = min(end, start + cap - 1) }
                partial = true
            }
        }
        guard start <= end || size == 0 else {
            release()
            send(connection, header: "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }

        let length = size == 0 ? 0 : end - start + 1
        var header = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        if options.sendsLength { header += "Content-Length: \(length)\r\n" }
        header += "ETag: \(etag)\r\nConnection: close\r\nContent-Type: \(options.contentType)\r\n"
        if let disposition = options.contentDisposition { header += "Content-Disposition: \(disposition)\r\n" }
        if options.supportsRanges { header += "Accept-Ranges: bytes\r\n" }
        if partial { header += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
        header += "\r\n"

        if method == "HEAD" || length == 0 {
            if admitted { release() }
            send(connection, header: header)
            return
        }
        let slow = start == 0 && length > 1
        let rate = options.bytesPerSecond.map { slow ? $0 / options.slowFirstSegmentDivisor : $0 }
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            release()
            connection.cancel()
            return
        }
        try? handle.seek(toOffset: UInt64(start))
        lock.lock()
        var cutAfter: Int64?
        if options.drops > 0, let bytes = options.dropAfterBytes, length > Int64(bytes) {
            options.drops -= 1
            cutAfter = Int64(bytes)
        }
        lock.unlock()
        let body = Body(handle: handle, server: self)
        connection.send(content: Data(header.utf8), completion: .contentProcessed { [self] error in
            if error != nil {
                body.end()
                return connection.cancel()
            }
            pump(connection, body: body, left: length, cutAfter: cutAfter, rate: rate)
        })
    }

    /// Gives back a slot taken at admission when the response turns out to have no body.
    private func release() {
        lock.lock()
        active -= 1
        lock.unlock()
    }

    /// Closes the file and counts the body as finished exactly once, however it ends.
    private final class Body: @unchecked Sendable {
        let handle: FileHandle
        weak var server: RangeServer?
        private var ended = false
        init(handle: FileHandle, server: RangeServer) {
            self.handle = handle
            self.server = server
        }
        func end() {
            guard let server else { return }
            server.lock.lock()
            defer { server.lock.unlock() }
            guard !ended else { return }
            ended = true
            server.active -= 1
            try? handle.close()
        }
    }

    private func pump(_ connection: NWConnection, body: Body, left: Int64, cutAfter: Int64?, rate: Int?) {
        let handle = body.handle
        if let cutAfter, cutAfter <= 0 {
            // An abrupt close mid-body, which the client sees as a lost connection.
            body.end()
            return connection.forceCancel()
        }
        guard left > 0 else {
            body.end()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        let chunkSize = Int64(rate == nil ? 256 * 1024 : 32 * 1024)
        let chunk = (try? handle.read(upToCount: Int(min(chunkSize, left, cutAfter ?? left)))) ?? Data()
        guard !chunk.isEmpty else {
            body.end()
            return connection.cancel()
        }
        connection.send(content: chunk, completion: .contentProcessed { [self] error in
            if error != nil {
                // The client cancelled (a clipped or stolen segment); that is normal, not a failure.
                body.end()
                return connection.cancel()
            }
            let sent = Int64(chunk.count)
            let next: @Sendable () -> Void = {
                self.pump(connection, body: body, left: left - sent, cutAfter: cutAfter.map { $0 - sent }, rate: rate)
            }
            if let rate {
                queue.asyncAfter(deadline: .now() + Double(chunk.count) / Double(rate), execute: next)
            } else {
                queue.async(execute: next)
            }
        })
    }

    private func send(_ connection: NWConnection, header: String) {
        connection.send(content: Data(header.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

/// Guards a continuation that two listener states could otherwise resume twice.
private final class Resumed: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func once() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
