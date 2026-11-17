import CFerryLT

public struct TorrentError: Error, CustomStringConvertible {
    public let description: String
}

public struct TorrentStatus: Sendable {
    public let progress: Float
    public let totalDone: Int64
    public let totalWanted: Int64
    public let numPeers: Int32
    public let isSeeding: Bool
    public let isPaused: Bool
    public let error: String
}

/// Thin owner of one libtorrent session through the ferry_lt C shim.
public final class TorrentSession {
    private let raw: OpaquePointer

    public init(listen: String, discovery: Bool) throws {
        var err = [CChar](repeating: 0, count: 256)
        guard let s = ferry_session_create(listen, discovery ? 1 : 0, &err, err.count) else {
            throw TorrentError(description: String(decoding: err.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
        raw = s
    }

    deinit { ferry_session_destroy(raw) }

    public var listenPort: Int { Int(ferry_session_listen_port(raw)) }

    public static func createTorrent(file: String, output: String) throws {
        try check { ferry_create_torrent(file, output, 0, $0, $1) }
    }

    public func addTorrentFile(_ path: String, savePath: String) throws -> Int32 {
        try Self.check { ferry_add_torrent_file(raw, path, savePath, $0, $1) }
    }

    public func addMagnet(_ uri: String, savePath: String) throws -> Int32 {
        try Self.check { ferry_add_magnet(raw, uri, savePath, $0, $1) }
    }

    public func connectPeer(_ id: Int32, ip: String, port: Int) throws {
        try Self.check { ferry_connect_peer(raw, id, ip, Int32(port), $0, $1) }
    }

    public func pause(_ id: Int32) -> Bool { ferry_pause(raw, id) == 0 }
    public func resume(_ id: Int32) -> Bool { ferry_resume(raw, id) == 0 }
    public func remove(_ id: Int32, deleteFiles: Bool) -> Bool { ferry_remove(raw, id, deleteFiles ? 1 : 0) == 0 }

    public func status(_ id: Int32) -> TorrentStatus? {
        var s = ferry_status()
        guard ferry_status_get(raw, id, &s) == 0 else { return nil }
        let error = withUnsafeBytes(of: s.error) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return TorrentStatus(progress: s.progress, totalDone: s.total_done, totalWanted: s.total_wanted,
                             numPeers: s.num_peers, isSeeding: s.is_seeding != 0, isPaused: s.is_paused != 0,
                             error: error)
    }

    @discardableResult
    private static func check(_ call: (UnsafeMutablePointer<CChar>, Int) -> Int32) throws -> Int32 {
        var err = [CChar](repeating: 0, count: 256)
        let result = err.withUnsafeMutableBufferPointer { call($0.baseAddress!, $0.count) }
        guard result >= 0 else {
            throw TorrentError(description: String(decoding: err.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
        return result
    }
}
