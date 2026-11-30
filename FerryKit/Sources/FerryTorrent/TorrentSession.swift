import CFerryLT

public struct TorrentError: Error, CustomStringConvertible {
    public let description: String
}

public struct TorrentStatus: Sendable {
    public let state: Int32
    public let progress: Float
    public let totalDone: Int64
    public let totalWanted: Int64
    public let numPeers: Int32
    public let isSeeding: Bool
    public let isPaused: Bool
    public let hasMetadata: Bool
    public let totalUpload: Int64
    public let downloadRate: Int32
    public let error: String
    /// The magnet's dn until the file list arrives, then the torrent's own name.
    public let name: String
    public let infoHash: String
}

/// What a magnet link names, checked without a session.
public struct MagnetLink: Sendable, Equatable {
    public let name: String
    public let infoHash: String
}

/// Thin owner of one libtorrent session through the ferry_lt C shim. libtorrent's session is
/// thread-safe and the shim locks its own table, so the class may be shared.
public final class TorrentSession: @unchecked Sendable {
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

    /// Bytes a second each way; 0 is no cap. Covers local-network peers too.
    public func setRateLimits(upload: Int, download: Int) {
        ferry_session_set_rate_limits(raw, Int32(clamping: upload), Int32(clamping: download))
    }

    public static func createTorrent(file: String, output: String) throws {
        try check { ferry_create_torrent(file, output, 0, $0, $1) }
    }

    /// A magnet link for a .torrent file, as a seeder hands one out.
    public static func magnet(forTorrent path: String) throws -> String {
        var out = [CChar](repeating: 0, count: 8192)
        _ = try out.withUnsafeMutableBufferPointer { buffer in
            try check { ferry_make_magnet(path, buffer.baseAddress, buffer.count, $0, $1) }
        }
        return text(out)
    }

    /// Checks a magnet link (v1, v2 or hybrid) and reads its name and info hash; a bad hash is
    /// refused with libtorrent's reason.
    public static func parse(magnet uri: String) throws -> MagnetLink {
        var name = [CChar](repeating: 0, count: 512)
        var hash = [CChar](repeating: 0, count: 65)
        _ = try name.withUnsafeMutableBufferPointer { n in
            try hash.withUnsafeMutableBufferPointer { h in
                try check { ferry_parse_magnet(uri, n.baseAddress, n.count, h.baseAddress, h.count, $0, $1) }
            }
        }
        return MagnetLink(name: text(name), infoHash: text(hash))
    }

    private static func text(_ chars: [CChar]) -> String {
        String(decoding: chars.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    public func addTorrentFile(_ path: String, savePath: String) throws -> Int32 {
        try Self.check { ferry_add_torrent_file(raw, path, savePath, $0, $1) }
    }

    public func addMagnet(_ uri: String, savePath: String) throws -> Int32 {
        try Self.check { ferry_add_magnet(raw, uri, savePath, $0, $1) }
    }

    /// Adds a torrent from saved resume data, trusting its finished pieces without a recheck.
    public func addResume(_ path: String, savePath: String) throws -> Int32 {
        try Self.check { ferry_add_resume(raw, path, savePath, $0, $1) }
    }

    /// Saves this torrent's resume data to `path` atomically; waits up to 10 s.
    public func saveResume(_ id: Int32, to path: String) throws {
        try Self.check { ferry_save_resume(raw, id, path, $0, $1) }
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
        func string<T>(_ field: T) -> String {
            withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        return TorrentStatus(state: s.state, progress: s.progress, totalDone: s.total_done, totalWanted: s.total_wanted,
                             numPeers: s.num_peers, isSeeding: s.is_seeding != 0, isPaused: s.is_paused != 0,
                             hasMetadata: s.has_metadata != 0, totalUpload: s.total_upload, downloadRate: s.download_rate,
                             error: string(s.error), name: string(s.name), infoHash: string(s.info_hash))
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
