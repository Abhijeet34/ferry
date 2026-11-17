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
        /// False omits `Content-Length`, so the body ends when the connection closes.
        var sendsLength = true
    }

    let file: URL
    let size: Int64
    var options: Options
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ferry.test.range-server", attributes: .concurrent)
    private let lock = NSLock()
    private var requests = 0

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
                respond(connection, head: String(decoding: head[..<end.lowerBound], as: UTF8.self))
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
        let etag = requests > 1 ? (options.etagAfterFirstRequest ?? options.etag) : options.etag
        lock.unlock()

        var start: Int64 = 0
        var end: Int64 = size - 1
        var partial = false
        let ifRangeHolds = headers["if-range"].map { $0 == etag } ?? true
        if options.supportsRanges, ifRangeHolds, let range = headers["range"], range.hasPrefix("bytes=") {
            let bounds = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2, let lower = Int64(bounds[0]) {
                start = lower
                end = Int64(bounds[1]).map { min($0, size - 1) } ?? size - 1
                partial = true
            }
        }
        guard start <= end || size == 0 else {
            send(connection, header: "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }

        let length = size == 0 ? 0 : end - start + 1
        var header = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        if options.sendsLength { header += "Content-Length: \(length)\r\n" }
        header += "ETag: \(etag)\r\nConnection: close\r\nContent-Type: application/octet-stream\r\n"
        if let disposition = options.contentDisposition { header += "Content-Disposition: \(disposition)\r\n" }
        if options.supportsRanges { header += "Accept-Ranges: bytes\r\n" }
        if partial { header += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
        header += "\r\n"

        if method == "HEAD" || length == 0 {
            send(connection, header: header)
            return
        }
        let slow = start == 0 && length > 1
        let rate = options.bytesPerSecond.map { slow ? $0 / options.slowFirstSegmentDivisor : $0 }
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            connection.cancel()
            return
        }
        try? handle.seek(toOffset: UInt64(start))
        connection.send(content: Data(header.utf8), completion: .contentProcessed { [self] error in
            if error != nil {
                try? handle.close()
                return connection.cancel()
            }
            pump(connection, handle: handle, left: length, rate: rate)
        })
    }

    private func pump(_ connection: NWConnection, handle: FileHandle, left: Int64, rate: Int?) {
        guard left > 0 else {
            try? handle.close()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        let chunkSize = rate == nil ? 256 * 1024 : 32 * 1024
        let chunk = (try? handle.read(upToCount: Int(min(Int64(chunkSize), left)))) ?? Data()
        guard !chunk.isEmpty else {
            try? handle.close()
            return connection.cancel()
        }
        connection.send(content: chunk, completion: .contentProcessed { [self] error in
            if error != nil {
                // The client cancelled (a clipped or stolen segment); that is normal, not a failure.
                try? handle.close()
                return connection.cancel()
            }
            let next: @Sendable () -> Void = { self.pump(connection, handle: handle, left: left - Int64(chunk.count), rate: rate) }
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
