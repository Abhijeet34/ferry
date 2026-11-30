import Foundation

/// The extra tracker list: fetched at most once a day, kept in a file, and added to each torrent
/// in a tier below its own (PLAN.md Phase 4). Only http, https and udp trackers with a host count.
public enum TrackerList {
    /// The tier extra trackers join: below any tier a torrent names itself.
    public static let tier = 100
    /// More than this adds announces, not peers.
    public static let cap = 100
    public static let maxAge: TimeInterval = 24 * 3600

    /// The trackers in a list, one a line; anything else, blank lines and repeats are skipped.
    public static func parse(_ text: String) -> [String] {
        var seen = Set<String>()
        var trackers: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let candidate = line.trimmingCharacters(in: .whitespaces)
            guard let url = URL(string: candidate), let scheme = url.scheme?.lowercased(),
                  ["http", "https", "udp"].contains(scheme), let host = url.host(), !host.isEmpty,
                  seen.insert(candidate.lowercased()).inserted else { continue }
            trackers.append(candidate)
            if trackers.count == cap { break }
        }
        return trackers
    }

    /// The kept list, whatever its age; empty when there is none.
    public static func cached(at file: URL) -> [String] {
        (try? String(contentsOf: file, encoding: .utf8)).map(parse) ?? []
    }

    /// Fetches the list when the kept one is a day old or missing, and keeps it; a failed fetch
    /// leaves the kept list in use. Returns the list now in use.
    @discardableResult
    public static func refresh(from source: URL, into file: URL, now: Date = Date(),
                               fetch: (URL) async throws -> Data) async throws -> [String] {
        let modified = (try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) ?? nil
        if let modified, now.timeIntervalSince(modified) < maxAge { return cached(at: file) }
        let data = try await fetch(source)
        let trackers = parse(String(decoding: data, as: UTF8.self))
        // An empty or garbled answer must not replace a list that worked.
        guard !trackers.isEmpty else { return cached(at: file) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(trackers.joined(separator: "\n").utf8).write(to: file, options: .atomic)
        return trackers
    }
}
