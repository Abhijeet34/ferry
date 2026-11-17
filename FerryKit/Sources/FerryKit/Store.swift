import Foundation
import GRDB
import SQLite3

public struct DownloadRecord: Codable, Sendable, Equatable, Identifiable, FetchableRecord, MutablePersistableRecord {
    public enum Kind: String, Codable, Sendable { case http, torrent }
    public enum State: String, Codable, Sendable { case queued, active, paused, completed, failed }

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
        return migrator
    }

    // MARK: - Downloads

    /// Queues a URL. Only http, https and magnet are accepted, so a hostile share or deep link
    /// cannot make the engine open a file:// or custom-scheme URL.
    @discardableResult
    public func add(url string: String, sha256: String? = nil, now: Date = Date()) throws -> DownloadRecord {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        // Checked here, when the owner can still fix it, not after the download finishes.
        let checksum = sha256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let checksum, checksum.count != 64 || !checksum.allSatisfy(\.isHexDigit) {
            throw StoreError.invalidChecksum(sha256 ?? "")
        }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() else {
            throw StoreError.unsupportedURL(trimmed)
        }
        let kind: DownloadRecord.Kind
        if scheme == "http" || scheme == "https", let host = url.host(), !host.isEmpty {
            kind = .http
        } else if scheme == "magnet" {
            kind = .torrent
        } else {
            throw StoreError.unsupportedURL(trimmed)
        }
        var record = DownloadRecord(
            id: nil, url: trimmed, kind: kind, state: .queued, fileName: nil, totalBytes: nil,
            receivedBytes: 0, validator: nil, priority: 0, sha256: checksum, lastError: nil, createdAt: now, updatedAt: now
        )
        try writer.write { db in try record.insert(db) }
        return record
    }

    /// Highest priority first, then oldest first: the order the scheduler starts them.
    public func downloads() throws -> [DownloadRecord] {
        try writer.read { db in
            try DownloadRecord.order(Column("priority").desc, Column("createdAt"), Column("id")).fetchAll(db)
        }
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
    public func update(_ downloadID: Int64, now: Date = Date(), _ change: (inout DownloadRecord) -> Void) throws {
        try writer.write { db in
            guard var record = try DownloadRecord.fetchOne(db, key: downloadID) else { return }
            change(&record)
            record.updatedAt = now
            try record.update(db)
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
