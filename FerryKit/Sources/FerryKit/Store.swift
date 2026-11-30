import Foundation
import GRDB
import SQLite3

public struct DownloadRecord: Codable, Sendable, Equatable, Identifiable, FetchableRecord, MutablePersistableRecord {
    /// `media` is a page link whose video yt-dlp finds (PLAN.md Phase 4b): the web engine fetches
    /// its streams and joins them.
    public enum Kind: String, Codable, Sendable { case http, torrent, media }
    public enum State: String, Codable, Sendable, CaseIterable { case queued, active, paused, completed, failed }

    public static let databaseTableName = "download"

    public var id: Int64?
    public var url: String
    public var kind: Kind
    public var state: State
    public var fileName: String?
    public var totalBytes: Int64?
    public var receivedBytes: Int64
    /// ETag or Last-Modified seen at probe time; resume is only safe while it holds.
    public var validator: String?
    public var priority: Int
    /// The SHA-256 the owner supplied, lowercased; the finished file must match it.
    public var sha256: String?
    public var lastError: String?
    public var createdAt: Date
    public var updatedAt: Date
    /// When the first byte was asked for, and when the file was finished; the design shows both.
    public var startedAt: Date?
    public var finishedAt: Date?
    /// How many times the engine has started this download.
    public var attempts: Int
    /// The server's host, kept apart from the URL so lists and search need not parse it.
    public var host: String?
    /// The server's reply to a failed request, capped at `Store.replyLimit` bytes.
    public var serverReply: String?
    /// While a server is unreachable or busy, the download waits in the queue until this time.
    public var retryAt: Date? = nil
    /// Automatic retries in a row since the download last made progress or the owner acted.
    public var autoRetries: Int = 0
    /// A bookmark to the owner's folder the file was saved in; nil means Ferry's own folder.
    public var folder: Data? = nil
    /// The owner's folder could not be used when the file finished, so it went to Ferry's.
    public var folderMissed: Bool = false
    /// Not before this time: the owner chose Start later.
    public var startAfter: Date? = nil
    /// Starts only once the file fits; until then it waits in Up next instead of failing.
    public var waitsForRoom: Bool = false
    /// Seconds spent fetching, by Ferry's runs and by iOS's session, without pauses or waits:
    /// what "Time downloading" and its average speed are measured over.
    public var activeSeconds: Double = 0
    /// A torrent's info hash in hex (v1, or v2 when it has no v1), known once it is added.
    public var infoHash: String? = nil
    /// Peers a torrent is connected to, as of its engine's last beat.
    public var peers: Int = 0
    /// Bytes a torrent has sent to peers, all time.
    public var uploadedBytes: Int64 = 0
    /// A finished torrent still shared, and until when: it stops once it has sent this many times
    /// its size; 0 shares it until the owner stops it. Nil when it is not shared.
    public var seedGoal: Double? = nil
    /// `seedGoal` on a torrent not yet finished is the owner's choice in Add, kept until it
    /// finishes: a ratio as above, or this for Off. nil there follows Settings.
    public static let notShared = -1.0
    /// When the current sharing began.
    public var seedingSince: Date? = nil

    /// The owner's Start choice allows it now: not before its time, and, waiting for room, only
    /// once it fits. A size not known yet lets it run far enough to learn it.
    public func startAllowed(now: Date = Date(), freeSpace: Int64?) -> Bool {
        if state == .queued, let startAfter, startAfter > now { return false }
        if waitsForRoom, let totalBytes, let freeSpace, totalBytes - receivedBytes > freeSpace { return false }
        return true
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

/// One byte range of an HTTP download and how much of it is on disk, so a killed process
/// resumes from `flushed` instead of from zero.
public struct SegmentRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "segment"

    public var downloadID: Int64
    public var start: Int64
    public var end: Int64
    public var flushed: Int64

    public init(downloadID: Int64, start: Int64, end: Int64, flushed: Int64) {
        self.downloadID = downloadID
        self.start = start
        self.end = end
        self.flushed = flushed
    }
}

public enum StoreError: Error, Equatable {
    case unsupportedURL(String)
    /// A checksum that is not 64 hexadecimal characters.
    case invalidChecksum(String)
    case appGroupUnavailable(String)
    /// A newer build migrated this database; opening it would risk writing an old schema's rows.
    case databaseTooRecent
}

/// Words for the owner: the Add and Share sheets show these after "Ferry could not add this
/// link.", where the default text was "FerryKit.StoreError error 0".
extension StoreError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unsupportedURL: "Only web links (http or https) and magnet links can be added."
        case .invalidChecksum: "A checksum is 64 letters and numbers."
        case .appGroupUnavailable: "Ferry's storage is not available. Restart Ferry and try again."
        case .databaseTooRecent: "A newer version of Ferry made this list. Update Ferry to open it."
        }
    }
}

/// The one database the app, its extensions and widgets share.
public final class Store: Sendable {
    public let writer: any DatabaseWriter

    init(writer: any DatabaseWriter) throws {
        self.writer = writer
        try Self.migrator.migrate(writer)
        if try writer.read(Self.migrator.hasBeenSuperseded) {
            throw StoreError.databaseTooRecent
        }
    }

    /// For tests and previews.
    public static func inMemory() throws -> Store {
        try Store(writer: DatabaseQueue())
    }

    /// Opens (creating if needed) the database at `url` the way GRDB's DatabaseSharing guide
    /// prescribes for a file several processes write: coordinated open, persistent WAL so a
    /// read-only process can open it, and suspension notifications so iOS does not kill a
    /// process that holds a lock while suspended (0xdead10cc). The app posts
    /// `Database.suspendNotification` on entering the background and `resumeNotification` on return.
    public static func shared(at url: URL) throws -> Store {
        var opened: Result<Store, Error>?
        var coordinatorError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forMerging, error: &coordinatorError) { url in
            opened = Result { try Store(writer: DatabasePool(path: url.path, configuration: sharedConfiguration())) }
        }
        if let coordinatorError { throw coordinatorError }
        return try opened!.get()
    }

    /// Call with true when the app enters the background and false when it returns, so no
    /// shared store takes a new lock while the process may be suspended.
    public static func setSuspended(_ suspended: Bool) {
        NotificationCenter.default.post(name: suspended ? Database.suspendNotification : Database.resumeNotification, object: nil)
    }

    public static func appGroup(_ identifier: String) throws -> Store {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) else {
            throw StoreError.appGroupUnavailable(identifier)
        }
        // Library/Application Support rather than the container root: it is Apple's place for
        // app data, and the root is outside what devicectl may read, which hid the file in testing.
        let directory = container.appending(path: "Library/Application Support", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try shared(at: directory.appending(path: "ferry.sqlite"))
    }

    private static func sharedConfiguration() -> Configuration {
        var configuration = Configuration()
        configuration.observesSuspensionNotifications = true
        configuration.prepareDatabase { db in
            guard !db.configuration.readonly else { return }
            var flag: CInt = 1
            let code = withUnsafeMutablePointer(to: &flag) { pointer in
                sqlite3_file_control(db.sqliteConnection, nil, SQLITE_FCNTL_PERSIST_WAL, pointer)
            }
            guard code == SQLITE_OK else { throw DatabaseError(resultCode: ResultCode(rawValue: code)) }
        }
        return configuration
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.create(table: "download") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("url", .text).notNull()
                t.column("kind", .text).notNull()
                t.column("state", .text).notNull().indexed()
                t.column("fileName", .text)
                t.column("totalBytes", .integer)
                t.column("receivedBytes", .integer).notNull().defaults(to: 0)
                t.column("validator", .text)
                t.column("priority", .integer).notNull().defaults(to: 0)
                t.column("lastError", .text)
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
            }
            try db.create(table: "segment") { t in
                t.column("downloadID", .integer).notNull().references("download", onDelete: .cascade)
                t.column("start", .integer).notNull()
                t.column("end", .integer).notNull()
                t.column("flushed", .integer).notNull()
                t.primaryKey(["downloadID", "start"])
                t.check(sql: "start <= flushed AND flushed <= \"end\"")
            }
        }
        migrator.registerMigration("v2") { db in
            try db.alter(table: "download") { t in
                t.add(column: "sha256", .text)
            }
        }
        migrator.registerMigration("v3") { db in
            try db.alter(table: "download") { t in
                t.add(column: "startedAt", .datetime)
                t.add(column: "finishedAt", .datetime)
                t.add(column: "attempts", .integer).notNull().defaults(to: 0)
                t.add(column: "host", .text)
                t.add(column: "serverReply", .text)
            }
            // Older rows: the host comes from the URL, and a finished file's last change is when it finished.
            let rows = try Row.fetchAll(db, sql: "SELECT id, url FROM download")
            for row in rows {
                let url: String = row["url"]
                try db.execute(sql: "UPDATE download SET host = ? WHERE id = ?", arguments: [Self.host(of: url), row["id"] as Int64])
            }
            try db.execute(sql: "UPDATE download SET finishedAt = updatedAt WHERE state = 'completed'")
            // Finished is paged by finish time, newest first; the index serves that order directly.
            try db.execute(sql: "CREATE INDEX download_state_finished ON download(state, finishedAt DESC, id DESC)")
            try db.create(virtualTable: "downloadSearch", using: FTS5()) { t in
                t.synchronize(withTable: "download")
                t.tokenizer = .unicode61()
                t.column("fileName")
                t.column("host")
            }
        }
        migrator.registerMigration("v4") { db in
            // A waiting download has no file name until it starts, so the link is searched too.
            try db.dropFTS5SynchronizationTriggers(forTable: "downloadSearch")
            try db.drop(table: "downloadSearch")
            try db.create(virtualTable: "downloadSearch", using: FTS5()) { t in
                t.synchronize(withTable: "download")
                t.tokenizer = .unicode61()
                t.column("fileName")
                t.column("host")
                t.column("url")
            }
        }
        migrator.registerMigration("v5") { db in
            try db.alter(table: "download") { t in
                t.add(column: "retryAt", .datetime)
                t.add(column: "autoRetries", .integer).notNull().defaults(to: 0)
            }
        }
        migrator.registerMigration("v6") { db in
            try db.alter(table: "download") { t in
                t.add(column: "folder", .blob)
                t.add(column: "folderMissed", .boolean).notNull().defaults(to: false)
            }
        }
        migrator.registerMigration("v7") { db in
            try db.alter(table: "download") { t in
                t.add(column: "startAfter", .datetime)
                t.add(column: "waitsForRoom", .boolean).notNull().defaults(to: false)
            }
        }
        migrator.registerMigration("v8") { db in
            try db.alter(table: "download") { t in
                t.add(column: "activeSeconds", .double).notNull().defaults(to: 0)
            }
        }
        migrator.registerMigration("v9") { db in
            try db.alter(table: "download") { t in
                t.add(column: "infoHash", .text)
                t.add(column: "peers", .integer).notNull().defaults(to: 0)
                t.add(column: "uploadedBytes", .integer).notNull().defaults(to: 0)
            }
        }
        migrator.registerMigration("v10") { db in
            try db.alter(table: "download") { t in
                t.add(column: "seedGoal", .double)
                t.add(column: "seedingSince", .datetime)
            }
        }
        return migrator
    }

    // MARK: - Downloads

    /// Queues a URL. Only http, https and magnet are accepted, so a hostile share or deep link
    /// cannot make the engine open a file:// or custom-scheme URL.
    @discardableResult
    /// `fileName` is a name the owner chose; it passes the same sanitizing as a server's name.
    /// `startAfter` and `waitsForRoom` are the owner's Start choice; neither starts it early.
    /// `media` marks a web page whose video is fetched instead of the page itself; it passes the
    /// same gate, so only an http(s) page can be one.
    public func add(url string: String, sha256: String? = nil, fileName: String? = nil, startAfter: Date? = nil,
                    waitsForRoom: Bool = false, media: Bool = false, now: Date = Date()) throws -> DownloadRecord {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        // Checked here, when the owner can still fix it, not after the download finishes.
        let checksum = sha256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let checksum, checksum.count != 64 || !checksum.allSatisfy(\.isHexDigit) {
            throw StoreError.invalidChecksum(sha256 ?? "")
        }
        var kind = try Self.kind(ofLink: trimmed)
        if media {
            guard kind == .http else { throw StoreError.unsupportedURL(trimmed) }
            kind = .media
        }
        let chosenName = fileName.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : FileName.sanitize($0) }
        var record = DownloadRecord(
            id: nil, url: trimmed, kind: kind, state: .queued, fileName: chosenName, totalBytes: nil,
            receivedBytes: 0, validator: nil, priority: 0, sha256: checksum, lastError: nil, createdAt: now, updatedAt: now,
            startedAt: nil, finishedAt: nil, attempts: 0, host: Self.host(of: trimmed), serverReply: nil
        )
        record.startAfter = startAfter.flatMap { $0 > now ? $0 : nil }
        record.waitsForRoom = waitsForRoom
        try writer.write { db in try record.insert(db) }
        return record
    }

    /// The one rule for what Ferry accepts as a link, shared by every way a link gets in:
    /// http(s) with a host, or magnet. Widening it is a security change (AGENTS.md).
    private static func kind(ofLink trimmed: String) throws -> DownloadRecord.Kind {
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() else {
            throw StoreError.unsupportedURL(trimmed)
        }
        if scheme == "http" || scheme == "https", let host = url.host(), !host.isEmpty { return .http }
        if scheme == "magnet" { return .torrent }
        throw StoreError.unsupportedURL(trimmed)
    }

    /// Points a web download at a new link, for a file that moved or a link that expired. The
    /// link passes the same gate as `add(url:)`, web only, since a magnet is a different download;
    /// it starts over, since nothing fetched from the old link is known to belong to the new one.
    public func replaceLink(_ id: Int64, with string: String, now: Date = Date()) throws {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        // A failed web download takes only another web link; a magnet is a new download.
        guard try Self.kind(ofLink: trimmed) == .http else { throw StoreError.unsupportedURL(trimmed) }
        try writer.write { db in
            try SegmentRecord.filter(Column("downloadID") == id).deleteAll(db)
            guard var record = try DownloadRecord.fetchOne(db, key: id) else { return }
            record.url = trimmed
            record.host = Self.host(of: trimmed)
            record.state = .queued
            record.lastError = nil
            record.serverReply = nil
            record.receivedBytes = 0
            record.totalBytes = nil
            record.fileName = nil
            record.validator = nil
            record.retryAt = nil
            record.autoRetries = 0
            record.updatedAt = now
            try record.update(db)
        }
    }

    /// Highest priority first, then oldest first: the order the scheduler starts them.
    public func downloads() throws -> [DownloadRecord] {
        try writer.read { db in
            try DownloadRecord.order(Column("priority").desc, Column("createdAt"), Column("id")).fetchAll(db)
        }
    }

    /// `unfinished()`'s query, one value so its plan test checks the query that runs.
    private static var unfinishedRequest: QueryInterfaceRequest<DownloadRecord> {
        let states = DownloadRecord.State.allCases.filter { $0 != .completed }.map(\.rawValue)
        return DownloadRecord
            .filter(states.contains(Column("state")))
            .order(Column("priority").desc, Column("createdAt"), Column("id"))
    }

    /// Every download not yet finished, in queue order. Read on every beat of the screen, so it
    /// reads through the state index instead of every row: with 20,000 finished downloads the
    /// whole-table read took the main thread about 190 ms a second on the iPhone 13.
    public func unfinished() throws -> [DownloadRecord] {
        try writer.read { db in try Self.unfinishedRequest.fetchAll(db) }
    }

    /// Bytes received and expected across this run of the queue, for the background task's
    /// progress: web downloads not yet finished or failed, plus those finished since `since`.
    /// History before it is left out, or thousands of old files held the bar near full. Unfinished
    /// rows read through the state index; finished ones through the Finished index from `since`.
    public func webByteTotals(finishedSince since: Date) throws -> (received: Int64, total: Int64) {
        try writer.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT COALESCE(SUM(receivedBytes), 0) AS received, COALESCE(SUM(totalBytes), 0) AS total
                FROM download WHERE kind = ? AND (state IN (?, ?, ?) OR (state = ? AND finishedAt >= ?))
                """, arguments: [DownloadRecord.Kind.http.rawValue, DownloadRecord.State.queued.rawValue,
                                 DownloadRecord.State.active.rawValue, DownloadRecord.State.paused.rawValue,
                                 DownloadRecord.State.completed.rawValue, since])
            return (row?["received"] ?? 0, row?["total"] ?? 0)
        }
    }

    /// The query plan of `unfinished()`, for the test that keeps it on the index.
    func explainUnfinished() throws -> String {
        try writer.read { db in
            let statement = try Self.unfinishedRequest.makePreparedRequest(db).statement
            return try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + statement.sql, arguments: statement.arguments)
                .map { $0["detail"] as String? ?? "" }.joined(separator: "; ")
        }
    }

    /// One page of finished downloads, newest first. Pass the last row of the previous page as
    /// `after`; a keyset page costs the same at row 20,000 as at row 1, which an offset would not.
    public func finishedPage(after last: DownloadRecord? = nil, limit: Int = 100) throws -> [DownloadRecord] {
        try writer.read { db in
            var request = DownloadRecord
                .filter(Column("state") == DownloadRecord.State.completed.rawValue)
                .order(Column("finishedAt").desc, Column("id").desc)
                .limit(limit)
            if let last, let finished = last.finishedAt, let id = last.id {
                request = request.filter(sql: "(finishedAt < ? OR (finishedAt = ? AND id < ?))", arguments: [finished, finished, id])
            }
            return try request.fetchAll(db)
        }
    }

    /// Each month with finished downloads, newest first, with how many finished in it and their
    /// bytes, for the month header ("412 files, 1.3 TB"). Walks the Finished index in order.
    public func finishedMonths(calendar: Calendar = .current) throws -> [(month: Date, count: Int, bytes: Int64)] {
        let rows = try writer.read { db in
            try Row.fetchAll(db, sql: "SELECT finishedAt, totalBytes FROM download WHERE state = 'completed' AND finishedAt IS NOT NULL ORDER BY finishedAt DESC")
        }
        var months: [(month: Date, count: Int, bytes: Int64)] = []
        for row in rows {
            guard let time: Date = row[0], let month = calendar.dateInterval(of: .month, for: time)?.start else { continue }
            let bytes: Int64 = row[1] ?? 0
            if months.last?.month == month {
                months[months.count - 1].count += 1
                months[months.count - 1].bytes += bytes
            } else {
                months.append((month, 1, bytes))
            }
        }
        return months
    }

    /// How many downloads finished in `period`, and their bytes, for Finished's Earlier rows.
    public func finishedTotals(in period: Range<Date>) throws -> (count: Int, bytes: Int64) {
        try writer.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT count(*), coalesce(sum(totalBytes), 0) FROM download
                WHERE state = 'completed' AND finishedAt >= ? AND finishedAt < ?
                """, arguments: [period.lowerBound, period.upperBound])
            return (row?[0] ?? 0, row?[1] ?? 0)
        }
    }

    /// Every finished download from `date` to now, newest first, for a jump to an older month.
    public func finished(since date: Date) throws -> [DownloadRecord] {
        try writer.read { db in
            try DownloadRecord
                .filter(Column("state") == DownloadRecord.State.completed.rawValue)
                .filter(Column("finishedAt") >= date)
                .order(Column("finishedAt").desc, Column("id").desc)
                .fetchAll(db)
        }
    }

    /// Downloads whose name or host has a word starting with each typed word, best match first.
    /// Empty or punctuation-only text matches nothing rather than everything.
    public func search(_ text: String, limit: Int = 50) throws -> [DownloadRecord] {
        guard let pattern = FTS5Pattern(matchingAllPrefixesIn: text) else { return [] }
        return try writer.read { db in
            try DownloadRecord.fetchAll(db, sql: """
                SELECT download.* FROM download
                JOIN downloadSearch ON downloadSearch.rowid = download.id
                WHERE downloadSearch MATCH ?
                ORDER BY downloadSearch.rank
                LIMIT ?
                """, arguments: [pattern, limit])
        }
    }

    /// The search screen's filters, each one a stored state, so a filter is exact.
    public enum Filter: String, CaseIterable, Sendable {
        case downloading, paused, needsAttention, seeding, finishedToday, torrents
    }

    /// The newest download of this exact link, in the queue or finished at any time, for the
    /// add sheet's duplicate warning. Read once per link typed or pasted; a scan of 20,000 rows
    /// is well inside that, so the link has no index of its own.
    public func latest(url: String) throws -> DownloadRecord? {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        return try writer.read { db in
            try DownloadRecord.filter(Column("url") == trimmed).order(Column("id").desc).fetchOne(db)
        }
    }

    /// The newest download of this torrent, matched by info hash, which two magnets for one
    /// torrent share even when their trackers or names differ.
    public func latest(infoHash: String) throws -> DownloadRecord? {
        try writer.read { db in
            try DownloadRecord.filter(Column("infoHash") == infoHash.lowercased()).order(Column("id").desc).fetchOne(db)
        }
    }

    public func downloads(matching filter: Filter, now: Date = Date(), calendar: Calendar = .current) throws -> [DownloadRecord] {
        try writer.read { db in try Self.request(filter, now: now, calendar: calendar).fetchAll(db) }
    }

    /// How many downloads each filter would show; a filter with none is hidden.
    public func counts(now: Date = Date(), calendar: Calendar = .current) throws -> [Filter: Int] {
        try writer.read { db in
            var counts: [Filter: Int] = [:]
            for filter in Filter.allCases {
                counts[filter] = try Self.request(filter, now: now, calendar: calendar).fetchCount(db)
            }
            return counts
        }
    }

    private static func request(_ filter: Filter, now: Date, calendar: Calendar) -> QueryInterfaceRequest<DownloadRecord> {
        let state = Column("state")
        switch filter {
        case .downloading: return DownloadRecord.filter(state == DownloadRecord.State.active.rawValue)
        case .paused: return DownloadRecord.filter(state == DownloadRecord.State.paused.rawValue)
        case .needsAttention: return DownloadRecord.filter(state == DownloadRecord.State.failed.rawValue)
        // A finished torrent still shared carries its goal (v10).
        case .seeding: return DownloadRecord.filter(state == DownloadRecord.State.completed.rawValue && Column("seedGoal") != nil)
        case .finishedToday:
            return DownloadRecord.filter(state == DownloadRecord.State.completed.rawValue && Column("finishedAt") >= calendar.startOfDay(for: now))
        case .torrents: return DownloadRecord.filter(Column("kind") == DownloadRecord.Kind.torrent.rawValue)
        }
    }

    /// A server's reply is kept for the error screen, but never more than this many bytes.
    public static let replyLimit = 4096

    /// `reply` cut to `replyLimit` bytes at a character boundary, so the stored text stays valid.
    public static func cappedReply(_ reply: String) -> String {
        guard reply.utf8.count > replyLimit else { return reply }
        var kept = 0
        var end = reply.startIndex
        for index in reply.indices {
            let size = reply[index].utf8.count
            guard kept + size <= replyLimit else { break }
            kept += size
            end = reply.index(after: index)
        }
        return String(reply[..<end])
    }

    static func host(of url: String) -> String? {
        guard let host = URL(string: url)?.host(), !host.isEmpty else { return nil }
        return host.lowercased()
    }

    public func remove(id: Int64) throws {
        _ = try writer.write { db in try DownloadRecord.deleteOne(db, key: id) }
    }

    // MARK: - Segments

    /// Replaces a download's segment map in one transaction, so a crash never leaves half of it.
    public func replaceSegments(_ segments: [SegmentRecord], for downloadID: Int64) throws {
        try writer.write { db in
            try SegmentRecord.filter(Column("downloadID") == downloadID).deleteAll(db)
            for segment in segments { try segment.insert(db) }
        }
    }

    /// Persists an engine checkpoint: the segment map and the download's length, validator and
    /// received bytes change together, so a reader never sees a map from one file and a
    /// validator from another.
    /// Adds time spent fetching; one statement, so concurrent runs and chunks cannot lose a sum.
    public func addActiveSeconds(_ seconds: Double, for downloadID: Int64) throws {
        guard seconds > 0 else { return }
        try writer.write { db in
            try db.execute(sql: "UPDATE download SET activeSeconds = activeSeconds + ? WHERE id = ?", arguments: [seconds, downloadID])
        }
    }

    public func saveCheckpoint(_ checkpoint: Checkpoint, for downloadID: Int64, now: Date = Date()) throws {
        try writer.write { db in
            try SegmentRecord.filter(Column("downloadID") == downloadID).deleteAll(db)
            for range in checkpoint.ranges {
                try SegmentRecord(downloadID: downloadID, start: range.start, end: range.end, flushed: range.flushed).insert(db)
            }
            try db.execute(
                sql: "UPDATE download SET totalBytes = ?, validator = ?, receivedBytes = ?, updatedAt = ? WHERE id = ?",
                arguments: [checkpoint.length, checkpoint.validator, checkpoint.receivedBytes, now, downloadID]
            )
        }
    }

    /// The last saved checkpoint, or nil when the download has no length, validator or segments yet.
    public func checkpoint(for downloadID: Int64) throws -> Checkpoint? {
        try writer.read { db in
            guard let record = try DownloadRecord.fetchOne(db, key: downloadID),
                  let length = record.totalBytes, let validator = record.validator else { return nil }
            let ranges = try SegmentRecord.filter(Column("downloadID") == downloadID).order(Column("start")).fetchAll(db)
                .map { Checkpoint.ByteRange(start: $0.start, end: $0.end, flushed: $0.flushed) }
            return ranges.isEmpty ? nil : Checkpoint(length: length, validator: validator, ranges: ranges)
        }
    }

    /// Records that bytes `start..<end` are on disk although they may not follow what was
    /// already flushed, as a background chunk finishing out of order does. The segment holding
    /// them is split around the range, then finished neighbours are merged, in one transaction,
    /// so any number of processes may report chunks without losing one another's.
    public func markOnDisk(_ start: Int64, _ end: Int64, for downloadID: Int64, now: Date = Date()) throws {
        try writer.write { db in
            let rows = try SegmentRecord.filter(Column("downloadID") == downloadID).order(Column("start")).fetchAll(db)
            var ranges: [Checkpoint.ByteRange] = []
            for row in rows {
                // Only the not-yet-flushed part of a segment can gain bytes.
                let gapStart = max(row.flushed, start), gapEnd = min(row.end, end)
                guard gapStart < gapEnd else {
                    ranges.append(Checkpoint.ByteRange(start: row.start, end: row.end, flushed: row.flushed))
                    continue
                }
                if gapStart == row.flushed {
                    ranges.append(Checkpoint.ByteRange(start: row.start, end: row.end, flushed: gapEnd))
                } else {
                    ranges.append(Checkpoint.ByteRange(start: row.start, end: gapStart, flushed: row.flushed))
                    ranges.append(Checkpoint.ByteRange(start: gapStart, end: row.end, flushed: gapEnd))
                }
            }
            var merged: [Checkpoint.ByteRange] = []
            for range in ranges {
                if let last = merged.last, last.flushed == last.end, last.end == range.start {
                    merged[merged.count - 1] = Checkpoint.ByteRange(start: last.start, end: range.end, flushed: range.flushed)
                } else {
                    merged.append(range)
                }
            }
            try SegmentRecord.filter(Column("downloadID") == downloadID).deleteAll(db)
            for range in merged {
                try SegmentRecord(downloadID: downloadID, start: range.start, end: range.end, flushed: range.flushed).insert(db)
            }
            let received = merged.reduce(Int64(0)) { $0 + ($1.flushed - $1.start) }
            try db.execute(sql: "UPDATE download SET receivedBytes = ?, updatedAt = ? WHERE id = ?", arguments: [received, now, downloadID])
        }
    }

    /// Changes one download in a transaction; a missing download is not an error, because the
    /// owner may have removed it while it ran.
    /// The network is back: downloads waiting out a retry delay are tried now, from a fresh count.
    public func clearRetryWaits(now: Date = Date()) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE download SET retryAt = NULL, autoRetries = 0, updatedAt = ? WHERE state = 'queued' AND retryAt IS NOT NULL", arguments: [now])
        }
    }

    /// Returns the row as written, or nil when there is no such download.
    @discardableResult
    public func update(_ downloadID: Int64, now: Date = Date(), _ change: (inout DownloadRecord) -> Void) throws -> DownloadRecord? {
        try writer.write { db in
            guard var record = try DownloadRecord.fetchOne(db, key: downloadID) else { return nil }
            change(&record)
            record.updatedAt = now
            try record.update(db)
            return record
        }
    }

    public func download(_ downloadID: Int64) throws -> DownloadRecord? {
        try writer.read { db in try DownloadRecord.fetchOne(db, key: downloadID) }
    }

    public func segments(for downloadID: Int64) throws -> [SegmentRecord] {
        try writer.read { db in
            try SegmentRecord.filter(Column("downloadID") == downloadID).order(Column("start")).fetchAll(db)
        }
    }
}
