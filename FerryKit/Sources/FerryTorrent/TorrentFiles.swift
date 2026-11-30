import Foundation

/// .torrent files Ferry has been given, kept by info hash: the queue holds the magnet link made
/// from one, which is all `Store.add(url:)` accepts, and the engine adds the kept file instead,
/// so its file list is never fetched from peers.
public enum TorrentFiles {
    /// Real .torrent files run to a few megabytes for torrents of many thousands of files.
    public static let maxBytes = 10 << 20

    public enum Refusal: Error, Equatable {
        case tooLarge
    }

    /// Checks the file with libtorrent, keeps a copy in `library`, and returns its magnet link
    /// and what that link names. A corrupt file is refused with libtorrent's reason.
    public static func admit(_ file: URL, into library: URL) throws -> (magnet: String, link: MagnetLink) {
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= maxBytes else { throw Refusal.tooLarge }
        let magnet = try TorrentSession.magnet(forTorrent: file.path)
        let link = try TorrentSession.parse(magnet: magnet)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let kept = library.appending(path: "\(link.infoHash).torrent")
        // Replaced, not kept beside: the same hash is the same torrent.
        if FileManager.default.fileExists(atPath: kept.path) { try FileManager.default.removeItem(at: kept) }
        try FileManager.default.copyItem(at: file, to: kept)
        return (magnet, link)
    }

    public static func kept(infoHash: String, in library: URL) -> URL? {
        let file = library.appending(path: "\(infoHash).torrent")
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    /// The `x.pe` peer hints a magnet carries ("1.2.3.4:6881", "[::1]:6881"), which a torrent
    /// added from its kept file would otherwise lose.
    public static func peerHints(in magnet: String) -> [(ip: String, port: Int)] {
        let items = URLComponents(string: magnet)?.queryItems ?? []
        return items.filter { $0.name == "x.pe" }.compactMap { item in
            guard let value = item.value, let colon = value.lastIndex(of: ":"), let port = Int(value[value.index(after: colon)...]) else { return nil }
            let host = value[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            return host.isEmpty ? nil : (host, port)
        }
    }
}
