import Foundation
import GRDB
import Testing
@testable import FerryKit

@Suite("Long lists and search")
struct ListsAndSearchTests {
    /// Inserts finished downloads with the given names, `step` seconds apart, newest last.
    private func seedFinished(_ store: Store, names: [String], host: String = "cdn.example.org", start: Date = Date(timeIntervalSince1970: 1_800_000_000), step: TimeInterval = 60) throws {
        try store.writer.write { db in
            for (index, name) in names.enumerated() {
                let finished = start.addingTimeInterval(Double(index) * step + tie(index))
                var record = DownloadRecord(
                    id: nil, url: "https://\(host)/\(name)", kind: .http, state: .completed, fileName: name, totalBytes: 1, receivedBytes: 1,
                    validator: nil, priority: 0, sha256: nil, lastError: nil, createdAt: finished, updatedAt: finished,
                    startedAt: finished, finishedAt: finished, attempts: 1, host: host, serverReply: nil
                )
                try record.insert(db)
            }
        }
    }

    /// Lets a test make neighbouring rows share a finish time; none by default.
    var tie: (Int) -> TimeInterval = { _ in 0 }

    @Test func aVersion2DatabaseGainsHostsAndFinishTimes() throws {
        let queue = try DatabaseQueue()
        try Store.migrator.migrate(queue, upTo: "v2")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO download (url, kind, state, fileName, receivedBytes, priority, createdAt, updatedAt)
                VALUES ('https://CDN.Kernel.org/linux-6.18.tar.xz', 'http', 'completed', 'linux-6.18.tar.xz', 9, 0, '2026-11-17 08:02:00', '2026-11-17 08:02:00'),
                       ('magnet:?xt=urn:btih:dd8255ecdc7ca55fb0bbf81323d87062db1f6d1c', 'torrent', 'queued', NULL, 0, 0, '2026-11-17 09:00:00', '2026-11-17 09:00:00')
                """)
        }
        let store = try Store(writer: queue)
        let rows = try store.downloads()
        let linux = try #require(rows.first { $0.kind == .http })
        #expect(linux.host == "cdn.kernel.org")
        #expect(linux.finishedAt == linux.updatedAt)
        #expect(linux.attempts == 0)
        let magnet = try #require(rows.first { $0.kind == .torrent })
        #expect(magnet.host == nil)
        #expect(magnet.finishedAt == nil)
        // Rows that existed before the search table are searchable too.
        #expect(try store.search("linux").map(\.id) == [linux.id])
    }

    @Test func finishedPagesWalkEveryRowOnceNewestFirst() throws {
        let store = try Store.inMemory()
        // Rows finish in pairs at the same moment, so the id must break the tie.
        var seeder = self
        seeder.tie = { Double($0 / 2) * 60 }
        try seeder.seedFinished(store, names: (0..<250).map { "file-\($0).bin" }, step: 0)
        try store.add(url: "https://example.org/still-queued.iso")

        var seen: [Int64] = []
        var last: DownloadRecord?
        for _ in 0..<10 {
            let page = try store.finishedPage(after: last, limit: 100)
            guard !page.isEmpty else { break }
            seen += page.compactMap(\.id)
            last = page.last
        }
        #expect(seen.count == 250)
        #expect(Set(seen).count == 250)
        let order = try store.writer.read { db in
            try Int64.fetchAll(db, sql: "SELECT id FROM download WHERE state = 'completed' ORDER BY finishedAt DESC, id DESC")
        }
        #expect(seen == order)
    }

    @Test func aFinishedPageIsReadThroughItsIndex() throws {
        let store = try Store.inMemory()
        try seedFinished(store, names: ["a.bin", "b.bin"])
        let plan = try store.writer.read { db in
            try Row.fetchAll(db, sql: """
                EXPLAIN QUERY PLAN SELECT * FROM download WHERE state = 'completed'
                AND (finishedAt < '2027-01-01' OR (finishedAt = '2027-01-01' AND id < 5))
                ORDER BY finishedAt DESC, id DESC LIMIT 100
                """).map { $0["detail"] as String }.joined(separator: " ")
        }
        #expect(plan.contains("download_state_finished"), "plan: \(plan)")
        #expect(!plan.contains("TEMP B-TREE"), "a sort step means the index does not serve the order: \(plan)")
    }

    @Test func searchMatchesWordPrefixesInNamesAndHostsAndFollowsChanges() throws {
        let store = try Store.inMemory()
        try seedFinished(store, names: ["linux-6.18.tar.xz"], host: "cdn.kernel.org")
        try seedFinished(store, names: ["GIMP-3.2.0-arm64.dmg"], host: "download.gimp.org")
        #expect(try store.search("lin").compactMap(\.fileName) == ["linux-6.18.tar.xz"])
        #expect(try store.search("kern").compactMap(\.fileName) == ["linux-6.18.tar.xz"])
        #expect(try store.search("gimp arm").compactMap(\.fileName) == ["GIMP-3.2.0-arm64.dmg"])
        #expect(try store.search("kicad 8").isEmpty)
        #expect(try store.search("   ").isEmpty)
        #expect(try store.search("\"*").isEmpty)

        let gimp = try #require(try store.search("gimp").first?.id)
        try store.update(gimp) { $0.fileName = "krita-5.3.dmg" }
        #expect(try store.search("krita").map(\.id) == [gimp])
        // The link keeps its old words, so the name in it still finds the download.
        try store.update(gimp) { $0.url = "https://download.krita.org/krita-5.3.dmg" }
        #expect(try store.search("gimp arm").isEmpty)
        try store.remove(id: gimp)
        #expect(try store.search("krita").isEmpty)
    }

    @Test func eachFilterIsOneStoredState() throws {
        let store = try Store.inMemory()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        try seedFinished(store, names: ["today.iso"], start: now.addingTimeInterval(-60))
        try seedFinished(store, names: ["last-week.iso"], start: now.addingTimeInterval(-7 * 86_400))
        let active = try #require(try store.add(url: "https://example.org/a.iso").id)
        try store.update(active) { $0.state = .active }
        let paused = try #require(try store.add(url: "https://example.org/b.iso").id)
        try store.update(paused) { $0.state = .paused }
        let failed = try #require(try store.add(url: "https://example.org/c.iso").id)
        try store.update(failed) { $0.state = .failed }
        try store.add(url: "magnet:?xt=urn:btih:dd8255ecdc7ca55fb0bbf81323d87062db1f6d1c")
        // A finished torrent still shared is in Seeding; one that stopped sharing is not.
        let shared = try #require(try store.add(url: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567").id)
        try store.update(shared) { $0.state = .completed; $0.finishedAt = now.addingTimeInterval(-7 * 86_400); $0.seedGoal = 1 }
        let stopped = try #require(try store.add(url: "magnet:?xt=urn:btih:1123456789abcdef0123456789abcdef01234567").id)
        try store.update(stopped) { $0.state = .completed; $0.finishedAt = now.addingTimeInterval(-7 * 86_400) }

        let counts = try store.counts(now: now, calendar: calendar)
        #expect(counts == [.downloading: 1, .paused: 1, .needsAttention: 1, .seeding: 1, .finishedToday: 1, .torrents: 3])
        #expect(try store.downloads(matching: .seeding, now: now, calendar: calendar).map(\.id) == [shared])
        #expect(try store.downloads(matching: .finishedToday, now: now, calendar: calendar).compactMap(\.fileName) == ["today.iso"])
    }

    @Test func aServerReplyIsCappedAtACharacterBoundary() {
        #expect(Store.cappedReply("404 Not Found") == "404 Not Found")
        // 4095 ASCII bytes, then a four-byte character that would cross the limit.
        let reply = String(repeating: "a", count: 4095) + "🛳" + String(repeating: "b", count: 100)
        let capped = Store.cappedReply(reply)
        #expect(capped.utf8.count == 4095)
        #expect(capped.allSatisfy { $0 == "a" })
        #expect(Store.cappedReply(String(repeating: "é", count: 5000)).utf8.count == 4096)
    }

    @Test func addRecordsTheHost() throws {
        let store = try Store.inMemory()
        #expect(try store.add(url: "https://Download.Fedoraproject.org/pub/x.iso").host == "download.fedoraproject.org")
        #expect(try store.add(url: "magnet:?xt=urn:btih:dd8255ecdc7ca55fb0bbf81323d87062db1f6d1c").host == nil)
    }

    /// Goal 12's budgets, on this Mac: the device numbers come from Instruments on the iPhone 13.
    @Test func twentyThousandFinishedRowsStayInsideTheBudgets() throws {
        let store = try Store.inMemory()
        try seedFinished(store, names: (0..<20_000).map { "release-\($0)-arm64.iso" }, step: 30)
        let clock = ContinuousClock()
        var first: [DownloadRecord] = []
        let page = clock.measure { first = (try? store.finishedPage()) ?? [] }
        #expect(first.count == 100)
        #expect(page < .milliseconds(100), "first page took \(page)")
        var deep: [DownloadRecord] = []
        var last = first.last
        for _ in 0..<150 { deep = try store.finishedPage(after: last); last = deep.last }
        let deepPage = clock.measure { _ = try? store.finishedPage(after: last) }
        #expect(deepPage < .milliseconds(100), "page 151 took \(deepPage)")
        for typed in ["r", "re", "rel", "release 1999"] {
            let keystroke = clock.measure { _ = try? store.search(typed) }
            #expect(keystroke < .milliseconds(50), "search \"\(typed)\" took \(keystroke)")
        }
    }

    @Test func aWaitingDownloadIsFoundByTheNameInItsLink() throws {
        let store = try Store.inMemory()
        let queued = try store.add(url: "https://mirror.example.org/big/Blender-5.2-macos.dmg?token=abc")
        try store.add(url: "https://mirror.example.org/big/Xcode_27.1.xip")
        #expect(queued.fileName == nil)
        #expect(try store.search("blender").map(\.id) == [queued.id])
        #expect(try store.search("blend mac").map(\.id) == [queued.id])
    }

    @Test func aVersion3DatabaseKeepsItsRowsSearchable() throws {
        let queue = try DatabaseQueue()
        try Store.migrator.migrate(queue, upTo: "v3")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO download (url, kind, state, receivedBytes, priority, createdAt, updatedAt, attempts, host)
                VALUES ('https://cdn.kernel.org/linux-6.18.tar.xz', 'http', 'queued', 0, 0, '2026-11-18', '2026-11-18', 0, 'cdn.kernel.org')
                """)
        }
        try Store.migrator.migrate(queue)
        let count = try queue.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM downloadSearch WHERE downloadSearch MATCH 'linux*'")
        }
        #expect(count == 1)
    }

    @Test func finishedMonthsCountEachMonthNewestFirst() throws {
        let store = try Store.inMemory()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let day: TimeInterval = 86_400
        // 2027-01-15, then 40 days back (December), then 70 days back (November).
        let start = Date(timeIntervalSince1970: 1_799_971_200)
        try seedFinished(store, names: ["nov-a", "nov-b"], start: start.addingTimeInterval(-70 * day))
        try seedFinished(store, names: ["dec-a"], start: start.addingTimeInterval(-40 * day))
        try seedFinished(store, names: ["jan-a", "jan-b", "jan-c"], start: start)

        let months = try store.finishedMonths(calendar: calendar)
        #expect(months.map(\.count) == [3, 1, 2])
        #expect(months.map(\.bytes) == [3, 1, 2])
        #expect(months.map { calendar.component(.month, from: $0.month) } == [1, 12, 11])

        let sinceDecember = try store.finished(since: months[1].month)
        #expect(sinceDecember.compactMap(\.fileName) == ["jan-c", "jan-b", "jan-a", "dec-a"])
    }

    @Test func finishedTotalsCountOnlyTheirPeriod() throws {
        let store = try Store.inMemory()
        let day: TimeInterval = 86_400
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try seedFinished(store, names: ["old"], start: now.addingTimeInterval(-10 * day))
        try seedFinished(store, names: ["yesterday-a", "yesterday-b"], start: now.addingTimeInterval(-day))
        try seedFinished(store, names: ["today"], start: now)
        try store.add(url: "https://cdn.example.org/waiting.iso")

        let yesterday = try store.finishedTotals(in: now.addingTimeInterval(-1.5 * day)..<now.addingTimeInterval(-0.5 * day))
        #expect(yesterday.count == 2)
        #expect(yesterday.bytes == 2)
        let older = try store.finishedTotals(in: .distantPast..<now.addingTimeInterval(-7 * day))
        #expect(older.count == 1)
        #expect(try store.finishedTotals(in: now.addingTimeInterval(day)..<now.addingTimeInterval(2 * day)).count == 0)
    }

    /// The screen reads unfinished downloads every second; with thousands finished it must read
    /// only the unfinished ones, through the state index.
    @Test func unfinishedSkipsFinishedRowsAndReadsThroughTheIndex() throws {
        let store = try Store.inMemory()
        let waiting = try #require(try store.add(url: "https://example.com/a.iso").id)
        let failed = try #require(try store.add(url: "https://example.com/b.iso").id)
        try store.update(failed) { $0.state = .failed }
        for index in 0..<50 {
            let id = try #require(try store.add(url: "https://example.com/done-\(index).zip").id)
            try store.update(id) {
                $0.state = .completed
                $0.finishedAt = Date()
            }
        }
        #expect(try store.unfinished().compactMap(\.id) == [waiting, failed])
        let plan = try store.explainUnfinished()
        // Any state index will do; what matters is that the beat never walks the whole table.
        #expect(plan.contains("USING INDEX") && !plan.contains("SCAN download"), "the query scans the table: \(plan)")
    }

    /// The background task's progress covers this run of the queue: web downloads still to come
    /// and those finished since the task began, never the history before it. Counting history made
    /// the bar sit near full with thousands of old files. Failures are left out.
    @Test func webByteTotalsCoverOnlyThisRunOfTheQueue() throws {
        let store = try Store.inMemory()
        let began = Date(timeIntervalSince1970: 1_000_000)
        let rows: [(DownloadRecord.State, Int64, Int64?, Date?)] = [
            (.completed, 100, 100, began.addingTimeInterval(60)),
            (.completed, 9_000, 9_000, began.addingTimeInterval(-86_400)),
            (.active, 40, 90, nil), (.queued, 0, nil, nil), (.failed, 70, 500, nil), (.paused, 5, 10, nil),
        ]
        for (index, (state, received, total, finished)) in rows.enumerated() {
            let id = try #require(try store.add(url: "https://example.com/\(index).bin").id)
            try store.update(id) {
                $0.state = state
                $0.receivedBytes = received
                $0.totalBytes = total
                $0.finishedAt = finished
            }
        }
        let sums = try store.webByteTotals(finishedSince: began)
        #expect(sums.received == 145 && sums.total == 200)
    }
}

