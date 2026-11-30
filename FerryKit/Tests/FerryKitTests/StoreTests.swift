import Foundation
import GRDB
import Testing
@testable import FerryKit

@Suite("Store")
struct StoreTests {
    @Test func addClassifiesHTTPAndMagnet() throws {
        let store = try Store.inMemory()
        let http = try store.add(url: "  https://example.com/a.iso \n")
        let magnet = try store.add(url: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567")
        #expect(http.kind == .http)
        #expect(http.url == "https://example.com/a.iso")
        #expect(http.state == .queued)
        #expect(magnet.kind == .torrent)
        #expect(try store.downloads().count == 2)
    }

    @Test(arguments: ["file:///etc/passwd", "javascript:alert(1)", "http://", "ftp://example.com/a", "example.com/a", ""])
    func addRefusesAnythingElse(url: String) throws {
        let store = try Store.inMemory()
        #expect(throws: StoreError.unsupportedURL(url)) { try store.add(url: url) }
        #expect(try store.downloads().isEmpty)
    }

    @Test func latestFindsTheNewestDownloadOfALink() throws {
        let store = try Store.inMemory()
        _ = try store.add(url: "https://example.com/a.iso")
        let newer = try store.add(url: "https://example.com/a.iso")
        _ = try store.add(url: "https://example.com/b.iso")
        #expect(try store.latest(url: " https://example.com/a.iso\n")?.id == newer.id)
        #expect(try store.latest(url: "https://example.com/c.iso") == nil)
    }

    @Test func downloadsComeInSchedulerOrder() throws {
        let store = try Store.inMemory()
        let base = Date(timeIntervalSince1970: 1_000)
        let older = try store.add(url: "https://example.com/1", now: base)
        let newer = try store.add(url: "https://example.com/2", now: base.addingTimeInterval(10))
        var urgent = try store.add(url: "https://example.com/3", now: base.addingTimeInterval(20))
        urgent.priority = 5
        try store.writer.write { db in try urgent.update(db) }
        #expect(try store.downloads().map(\.id) == [urgent.id, older.id, newer.id])
    }

    @Test func segmentsAreReplacedWholeAndDeletedWithTheirDownload() throws {
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: "https://example.com/a").id)
        try store.replaceSegments([
            SegmentRecord(downloadID: id, start: 0, end: 50, flushed: 10),
            SegmentRecord(downloadID: id, start: 50, end: 100, flushed: 50),
        ], for: id)
        try store.replaceSegments([SegmentRecord(downloadID: id, start: 0, end: 100, flushed: 60)], for: id)
        #expect(try store.segments(for: id) == [SegmentRecord(downloadID: id, start: 0, end: 100, flushed: 60)])
        try store.remove(id: id)
        #expect(try store.segments(for: id).isEmpty)
    }

    @Test func aSegmentFlushedPastItsEndIsRefusedAndTheOldMapSurvives() throws {
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: "https://example.com/a").id)
        let good = SegmentRecord(downloadID: id, start: 0, end: 100, flushed: 40)
        try store.replaceSegments([good], for: id)
        #expect(throws: DatabaseError.self) {
            try store.replaceSegments([SegmentRecord(downloadID: id, start: 0, end: 100, flushed: 101)], for: id)
        }
        #expect(try store.segments(for: id) == [good])
    }

    @Test func aSecondProcessSeesWritesThroughTheSharedFile() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ferry-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "ferry.sqlite")
        // Two independent pools on one file stand in for the app and its share extension.
        let app = try Store.shared(at: path)
        let shareExtension = try Store.shared(at: path)
        try shareExtension.add(url: "https://example.com/shared")
        #expect(try app.downloads().map(\.url) == ["https://example.com/shared"])
    }

    @Test func addKeepsAChecksumLowercasedAndRefusesMalformedOnes() throws {
        let store = try Store.inMemory()
        let digest = String(repeating: "AB", count: 32)
        let record = try store.add(url: "https://example.com/a.iso", sha256: "  \(digest) ")
        #expect(record.sha256 == digest.lowercased())
        for bad in ["abc", String(repeating: "z", count: 64), String(repeating: "a", count: 65)] {
            #expect(throws: StoreError.invalidChecksum(bad)) { try store.add(url: "https://example.com/b.iso", sha256: bad) }
        }
        #expect(try store.downloads().count == 1)
    }

    @Test func chunksFinishingOutOfOrderSplitThenMergeTheMap() throws {
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: "https://example.com/a.bin").id)
        typealias Range = Checkpoint.ByteRange
        try store.saveCheckpoint(Checkpoint(length: 100, validator: "\"v1\"", ranges: [Range(start: 0, end: 100, flushed: 10)]), for: id)

        try store.markOnDisk(50, 60, for: id)
        #expect(try store.checkpoint(for: id)?.ranges == [Range(start: 0, end: 50, flushed: 10), Range(start: 50, end: 100, flushed: 60)])
        #expect(try store.download(id)?.receivedBytes == 20)

        try store.markOnDisk(10, 50, for: id)
        #expect(try store.checkpoint(for: id)?.ranges == [Range(start: 0, end: 100, flushed: 60)])

        // A chunk already on disk changes nothing.
        try store.markOnDisk(0, 30, for: id)
        #expect(try store.checkpoint(for: id)?.receivedBytes == 60)
    }

    @Test func everyOlderSchemaMigratesForwardKeepingItsRows() throws {
        let migrations = Store.migrator.migrations
        for (index, name) in migrations.enumerated() {
            let queue = try DatabaseQueue()
            try Store.migrator.migrate(queue, upTo: name)
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO download (url, kind, state, receivedBytes, priority, createdAt, updatedAt)
                    VALUES ('https://example.com/old', 'http', 'paused', 7, 0, '2026-11-17 00:00:00', '2026-11-17 00:00:00')
                    """)
            }
            let store = try Store(writer: queue)
            let rows = try store.downloads()
            #expect(rows.map(\.url) == ["https://example.com/old"], "from schema \(index + 1) of \(migrations.count)")
            #expect(rows.first?.receivedBytes == 7)
        }
    }

    /// Two magnets for one torrent differ in trackers and names but share the info hash.
    @Test func aTorrentIsFoundByItsInfoHash() throws {
        let store = try Store.inMemory()
        let hash = "0123456789abcdef0123456789abcdef01234567"
        let id = try #require(try store.add(url: "magnet:?xt=urn:btih:\(hash)&dn=One").id)
        #expect(try store.latest(infoHash: hash) == nil)
        try store.update(id) { $0.infoHash = hash }
        #expect(try store.latest(infoHash: hash.uppercased())?.id == id)
        #expect(try store.latest(infoHash: String(repeating: "f", count: 40)) == nil)
    }

    @Test func aDatabaseFromANewerBuildIsRefused() throws {
        let queue = try DatabaseQueue()
        try Store.migrator.migrate(queue)
        try queue.write { db in
            try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('from-the-future')")
        }
        #expect(throws: StoreError.databaseTooRecent) { try Store(writer: queue) }
    }

    /// "Paste a new link" on a failed download: the new link passes the same gate as adding one,
    /// and the download starts over from it with nothing of the old fault left.
    @Test func aNewLinkReplacesTheOldOneThroughTheSameGate() throws {
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: "https://old.example.com/a.iso").id)
        try store.update(id) {
            $0.state = .failed
            $0.lastError = "httpStatus(404)"
            $0.serverReply = "Not Found"
            $0.receivedBytes = 10
            $0.totalBytes = 100
            $0.fileName = "a.iso"
        }
        #expect(throws: StoreError.unsupportedURL("file:///etc/passwd")) { try store.replaceLink(id, with: "file:///etc/passwd") }
        #expect(throws: StoreError.unsupportedURL("magnet:?xt=urn:btih:abc")) { try store.replaceLink(id, with: "magnet:?xt=urn:btih:abc") }
        #expect(try store.download(id)?.url == "https://old.example.com/a.iso")

        try store.replaceLink(id, with: "  https://new.example.org/b.iso\n")
        let record = try #require(try store.download(id))
        #expect(record.url == "https://new.example.org/b.iso")
        #expect(record.host == "new.example.org")
        #expect(record.state == .queued)
        #expect(record.lastError == nil && record.serverReply == nil)
        #expect(record.receivedBytes == 0 && record.totalBytes == nil && record.fileName == nil)
    }
}

