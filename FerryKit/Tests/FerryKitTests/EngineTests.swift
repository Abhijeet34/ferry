import Foundation
import GRDB
import Synchronization
import Testing
@testable import FerryKit

@Suite("Download engine and background hand-off", .serialized)
struct EngineTests {
    private static let mib = 1 << 20

    private struct Served {
        let server: RangeServer
        let url: URL
        let sha256: String
    }

    private func serve(size: Int, in dir: URL, name: String = UUID().uuidString, _ options: RangeServer.Options = .init()) async throws -> Served {
        let sourceDir = dir.appendingPathComponent("src-\(name)")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let source = try Fixtures.randomFile(size: size, in: sourceDir)
        let server = try RangeServer(file: source, options: options)
        return Served(server: server, url: try await server.start(), sha256: try Fixtures.sha256(source))
    }

    private func engine(_ store: Store, in dir: URL, retryDelays: [Duration]? = nil, onProgress: @escaping @Sendable (DownloadEngine.Progress) -> Void = { _ in }, freeSpace: (@Sendable (URL) -> Int64?)? = nil, saveTarget: (@Sendable () -> DownloadEngine.SaveTarget)? = nil, atOnce: (@Sendable () -> Int)? = nil, speedLimit: (@Sendable () -> Int64?)? = nil, onNotice: @escaping @Sendable (DownloadRecord, NotificationRule.Kind) -> Void = { _, _ in }, resolveMedia: (@Sendable (String, String?) async throws -> [MediaStream])? = nil) throws -> DownloadEngine {
        let downloads = dir.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        var options = DownloadEngine.Options()
        options.connections = 4
        options.retryBaseDelay = .milliseconds(10)
        options.checkpointInterval = .milliseconds(20)
        if let retryDelays { options.retryDelays = retryDelays }
        if let freeSpace { options.freeSpace = freeSpace }
        if let saveTarget { options.saveTarget = saveTarget }
        if let atOnce { options.downloadsAtOnce = atOnce }
        if let speedLimit { options.speedLimit = speedLimit }
        if let resolveMedia { options.resolveMedia = resolveMedia }
        return DownloadEngine(store: store, directory: downloads, partials: dir.appendingPathComponent("Partials"), options: options,
                              onProgress: onProgress, onNotice: onNotice)
    }

    private func visibleFiles(_ engine: DownloadEngine) throws -> [String] {
        // Hidden names count too: nothing unfinished may sit in the visible folder under any name.
        try FileManager.default.contentsOfDirectory(atPath: engine.directory.path).filter { $0 != ".DS_Store" }.sorted()
    }

    /// Samples how many downloads run together until the engine is idle.
    private func mostAtOnce(_ engine: DownloadEngine) async -> Int {
        var most = 0
        while true {
            let running = await engine.runningIDs.count
            most = max(most, running)
            if running == 0 { return most }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func slow() -> RangeServer.Options {
        var options = RangeServer.Options()
        options.bytesPerSecond = 2 * Self.mib
        return options
    }

    @Test func noMoreDownloadsRunTogetherThanTheLimitAndAllFinishIntact() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = [try await serve(size: Self.mib, in: dir, name: "a", slow()),
                      try await serve(size: Self.mib, in: dir, name: "b", slow()),
                      try await serve(size: Self.mib, in: dir, name: "c", slow())]
        defer { served.forEach { $0.server.stop() } }
        let store = try Store.inMemory()
        for each in served { _ = try store.add(url: each.url.absoluteString) }
        let engine = try engine(store, in: dir, atOnce: { 2 })
        await engine.start()
        let most = await mostAtOnce(engine)
        await engine.idle()

        #expect(most == 2)
        #expect(try store.downloads().allSatisfy { $0.state == .completed })
        let hashes = try Set(visibleFiles(engine).map { try Fixtures.sha256(engine.directory.appending(path: $0)) })
        #expect(hashes == Set(served.map(\.sha256)))
    }

    @Test func aRaisedLimitStartsWaitingDownloadsWithoutARestart() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = [try await serve(size: 2 * Self.mib, in: dir, name: "a", slow()),
                      try await serve(size: 2 * Self.mib, in: dir, name: "b", slow()),
                      try await serve(size: 2 * Self.mib, in: dir, name: "c", slow())]
        defer { served.forEach { $0.server.stop() } }
        let store = try Store.inMemory()
        for each in served { _ = try store.add(url: each.url.absoluteString) }
        let limit = Mutex(1)
        let engine = try engine(store, in: dir, atOnce: { limit.withLock { $0 } })
        await engine.start()
        try await Task.sleep(for: .milliseconds(200))
        #expect(await engine.runningIDs.count == 1)
        limit.withLock { $0 = 3 }
        await engine.start()
        #expect(await engine.runningIDs.count == 3)
        await engine.idle()
        #expect(try store.downloads().allSatisfy { $0.state == .completed })
    }

    @Test func haltingOneLeavesTheOthersRunningAndGivesItsSlotToTheNext() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = [try await serve(size: 2 * Self.mib, in: dir, name: "a", slow()),
                      try await serve(size: Self.mib, in: dir, name: "b", slow()),
                      try await serve(size: Self.mib, in: dir, name: "c", slow())]
        defer { served.forEach { $0.server.stop() } }
        let store = try Store.inMemory()
        let ids = try served.map { try #require(try store.add(url: $0.url.absoluteString).id) }
        let engine = try engine(store, in: dir, atOnce: { 2 })
        await engine.start()
        try await Task.sleep(for: .milliseconds(200))
        #expect(Set(await engine.runningIDs) == [ids[0], ids[1]])
        try await engine.halt(ids[0]) { $0.state = .paused }
        #expect(Set(await engine.runningIDs) == [ids[1], ids[2]], "the paused slot did not go to the next download")
        await engine.idle()

        let records = try store.downloads()
        #expect(records.first { $0.id == ids[0] }?.state == .paused, "the halted download was started again")
        #expect(records.filter { $0.id != ids[0] }.allSatisfy { $0.state == .completed })
        #expect(try store.checkpoint(for: ids[0]) != nil, "the halted download lost what it had")
    }

    @Test func haltingSeveralNeverStartsOneOfThemInAFreedSlot() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = [try await serve(size: 2 * Self.mib, in: dir, name: "a", slow()),
                      try await serve(size: 2 * Self.mib, in: dir, name: "b", slow()),
                      try await serve(size: Self.mib, in: dir, name: "c", slow()),
                      try await serve(size: Self.mib, in: dir, name: "d", slow())]
        defer { served.forEach { $0.server.stop() } }
        let store = try Store.inMemory()
        let ids = try served.map { try #require(try store.add(url: $0.url.absoluteString).id) }
        let engine = try engine(store, in: dir, atOnce: { 2 })
        await engine.start()
        try await Task.sleep(for: .milliseconds(200))
        #expect(Set(await engine.runningIDs) == [ids[0], ids[1]])
        try await engine.halt(Array(ids[0...2])) { $0.state = .paused }
        #expect(await engine.runningIDs == [ids[3]], "a freed slot went to a download being paused")
        await engine.idle()

        let records = try store.downloads()
        #expect(records.filter { ids[0...2].contains($0.id ?? -1) }.allSatisfy { $0.state == .paused })
        #expect(records.first { $0.id == ids[2] }?.startedAt == nil, "the queued pick started before it was paused")
        #expect(records.first { $0.id == ids[3] }?.state == .completed)
    }

    /// A Pause that lands while a download is being saved waits for the save, and must not then
    /// turn the finished file back into a paused download that fetches it all again.
    @Test func haltingAFinishedDownloadLeavesItFinished() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = try await serve(size: Self.mib, in: dir)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString).id)
        let engine = try engine(store, in: dir)
        await engine.start()
        await engine.idle()
        try await engine.halt([id]) { $0.state = .paused }
        #expect(try store.download(id)?.state == .completed)
    }

    @Test func aScheduledDownloadStartsAtItsTimeWhileAnotherRuns() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let long = try await serve(size: 8 * Self.mib, in: dir, name: "long", slow())
        let later = try await serve(size: Self.mib, in: dir, name: "later")
        defer { long.server.stop(); later.server.stop() }
        let store = try Store.inMemory()
        _ = try store.add(url: long.url.absoluteString)
        let scheduled = try #require(try store.add(url: later.url.absoluteString, startAfter: Date().addingTimeInterval(0.5)).id)
        let engine = try engine(store, in: dir, atOnce: { 2 })
        await engine.start()
        // The long one takes about four seconds; the scheduled one is due after half of one.
        try await Task.sleep(for: .seconds(2))
        #expect(try store.download(scheduled)?.startedAt != nil, "the scheduled download waited for the other to finish")
        await engine.idle()
    }

    /// Files are sparse until written, so two that each fit alone would both start and then
    /// run the disk full; the second waits for the room the first one will use.
    @Test func runningDownloadsCountAgainstTheFreeSpace() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = [try await serve(size: 2 * Self.mib, in: dir, name: "a", slow()),
                      try await serve(size: 2 * Self.mib, in: dir, name: "b", slow())]
        defer { served.forEach { $0.server.stop() } }
        let store = try Store.inMemory()
        for item in served { _ = try store.add(url: item.url.absoluteString, waitsForRoom: true) }
        let free = Int64(3 * Self.mib)
        // The ids moving bytes at once: a run turned away for room never fetches.
        let moving = Mutex<(now: Set<Int64>, most: Int)>(([], 0))
        let engine = try engine(store, in: dir, onProgress: { progress in
            moving.withLock {
                if progress.receivedBytes > 0, progress.receivedBytes < (progress.totalBytes ?? .max) {
                    $0.now.insert(progress.downloadID)
                } else {
                    $0.now.remove(progress.downloadID)
                }
                $0.most = max($0.most, $0.now.count)
            }
        }, freeSpace: { _ in free }, atOnce: { 2 })
        await engine.start()
        await engine.idle()
        #expect(moving.withLock { $0.most } == 1, "both fetched together though only one fits")
        #expect(try store.downloads().allSatisfy { $0.state == .completed }, "the second never started once there was room")
    }

    @Test func aLongNameTakenTwiceIsNumberedWithinTheLimit() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = try await serve(size: 1024, in: dir)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let name = String(repeating: "a", count: 251) + ".bin"
        for _ in 0..<2 { _ = try store.add(url: served.url.absoluteString, fileName: name) }
        let engine = try engine(store, in: dir)
        await engine.start()
        await engine.idle()
        let records = try store.downloads()
        #expect(records.allSatisfy { $0.state == .completed }, "the second copy failed to save")
        #expect(Set(records.compactMap(\.fileName)).count == 2)
        #expect(records.allSatisfy { ($0.fileName?.utf8.count ?? 0) <= 255 })
    }

    /// A server that takes the connection and does not answer held Pause until the request timed
    /// out, a minute, and on expiry iOS could suspend Ferry before the pause was saved.
    @Test func pauseEndsAProbeTheServerNeverAnswers() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var options = RangeServer.Options()
        options.firstAnswerDelay = 60
        let served = try await serve(size: Self.mib, in: dir, options)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString).id)
        let engine = try engine(store, in: dir)
        await engine.start()
        try await Task.sleep(for: .milliseconds(300))
        let clock = ContinuousClock()
        let began = clock.now
        try await engine.halt([id]) { $0.state = .paused }
        #expect(clock.now - began < .seconds(2), "Pause waited for the server")
        let record = try store.download(id)
        #expect(record?.state == .paused)
        #expect(record?.lastError == nil, "a Pause was recorded as a failure")
    }

    @Test func aStoreThatCannotBeReadIsReportedNotTakenForAnEmptyQueue() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = try DatabaseQueue(path: dir.appending(path: "store.sqlite").path)
        let store = try Store(writer: queue)
        _ = try store.add(url: "https://example.com/a.iso")
        try queue.close()
        let events = Mutex<[String]>([])
        let engine = DownloadEngine(store: store, directory: dir, partials: dir.appending(path: "Partials"),
                                    onEvent: { event in events.withLock { $0.append(event) } })
        await engine.start()
        #expect(events.withLock { $0.contains { $0.hasPrefix("queue-read-failed") } }, "the failed read was silent")
    }

    @Test func aFailureAfterProgressIsTheFirstRetryAgain() {
        #expect(DownloadEngine.retryNumber(previous: 7, progressed: true) == 1)
        #expect(DownloadEngine.retryNumber(previous: 7, progressed: false) == 8)
        #expect(DownloadEngine.retryNumber(previous: 0, progressed: false) == 1)
    }

    /// Runs the queue and returns its average rate in bytes a second.
    private func rate(of engine: DownloadEngine, bytes: Int) async -> Double {
        let clock = ContinuousClock()
        let began = clock.now
        await engine.start()
        await engine.idle()
        return Double(bytes) / ((clock.now - began) / .seconds(1))
    }

    @Test func theSpeedLimitHoldsWithinATenthOverEveryConnection() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = try await serve(size: 8 * Self.mib, in: dir)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        _ = try store.add(url: served.url.absoluteString)
        let limit = Int64(2 * Self.mib)
        let engine = try engine(store, in: dir, speedLimit: { limit })
        let measured = await rate(of: engine, bytes: 8 * Self.mib)

        #expect(abs(measured - Double(limit)) / Double(limit) < 0.1, "measured \(Int(measured)) B/s against \(limit)")
        #expect(try Fixtures.sha256(engine.directory.appending(path: visibleFiles(engine)[0])) == served.sha256)
    }

    /// A limit set while every connection is asking for its whole range slows the download at
    /// once, holds the rate once the bytes already on their way are paid for, and the file
    /// still arrives intact.
    @Test func aLimitSetMidDownloadAppliesAtOnceOverAllItsConnections() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = try await serve(size: 128 * Self.mib, in: dir)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        _ = try store.add(url: served.url.absoluteString)
        let limit = Mutex<Int64?>(nil)
        let received = Mutex<Int64>(0)
        let engine = try engine(store, in: dir, onProgress: { progress in received.withLock { $0 = max($0, progress.receivedBytes) } }, speedLimit: { limit.withLock { $0 } })
        await engine.start()
        while received.withLock({ $0 }) < 8 * Int64(Self.mib) { try await Task.sleep(for: .milliseconds(5)) }
        let rate = Int64(4 * Self.mib)
        limit.withLock { $0 = rate }
        // What was already on its way when the limit came is paid back first, up to three
        // seconds' worth; the claim is the rate after that.
        try await Task.sleep(for: .seconds(4))
        let from = received.withLock { $0 }
        try await Task.sleep(for: .seconds(4))
        let measured = Double(received.withLock { $0 } - from) / 4
        // Still downloading through the window, or a finish inside it reads as a low rate.
        #expect(await engine.runningIDs.count == 1, "the download finished inside the measured window")
        limit.withLock { $0 = nil }
        await engine.idle()

        #expect(abs(measured - Double(rate)) / Double(rate) < 0.1, "measured \(Int(measured)) B/s against \(rate)")
        #expect(try Fixtures.sha256(engine.directory.appending(path: visibleFiles(engine)[0])) == served.sha256)
    }

    @Test func downloadsRunningTogetherShareOneSpeedLimit() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = [try await serve(size: 4 * Self.mib, in: dir, name: "a"), try await serve(size: 4 * Self.mib, in: dir, name: "b")]
        defer { served.forEach { $0.server.stop() } }
        let store = try Store.inMemory()
        for each in served { _ = try store.add(url: each.url.absoluteString) }
        let limit = Int64(2 * Self.mib)
        let engine = try engine(store, in: dir, atOnce: { 2 }, speedLimit: { limit })
        let measured = await rate(of: engine, bytes: 8 * Self.mib)

        #expect(abs(measured - Double(limit)) / Double(limit) < 0.1, "measured \(Int(measured)) B/s against \(limit)")
        #expect(try store.downloads().allSatisfy { $0.state == .completed })
    }

    @Test func resumingRunsAtOnceAndTheNewestGivesUpItsSlot() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = [try await serve(size: 2 * Self.mib, in: dir, name: "a", slow()),
                      try await serve(size: 2 * Self.mib, in: dir, name: "b", slow())]
        defer { served.forEach { $0.server.stop() } }
        let store = try Store.inMemory()
        let ids = try served.map { try #require(try store.add(url: $0.url.absoluteString).id) }
        let engine = try engine(store, in: dir, atOnce: { 1 })
        await engine.start()
        try await Task.sleep(for: .milliseconds(200))
        try await engine.halt(ids[0]) { $0.state = .paused }
        #expect(await engine.runningIDs == [ids[1]], "the paused slot did not go to the next")
        try await engine.runNow(ids[0]) { _ in }
        #expect(await engine.runningIDs == [ids[0]], "resuming did not run the download at once")
        #expect(try store.download(ids[1])?.state == .queued, "the one that gave up its slot is not waiting")
        await engine.idle()
        #expect(try store.downloads().allSatisfy { $0.state == .completed })
    }

    @Test func theQueueRunsByPriorityAndNamesFilesFromTheServer() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var first = RangeServer.Options()
        first.contentDisposition = #"attachment; filename="low.iso""#
        var second = RangeServer.Options()
        second.contentDisposition = #"attachment; filename*=UTF-8''high%20priority.zip"#
        let low = try await serve(size: 3 * Self.mib, in: dir, first)
        let high = try await serve(size: 2 * Self.mib + 7, in: dir, second)
        defer { low.server.stop(); high.server.stop() }

        let store = try Store.inMemory()
        let lowID = try #require(try store.add(url: low.url.absoluteString).id)
        let highID = try #require(try store.add(url: high.url.absoluteString).id)
        try store.update(highID) { $0.priority = 1 }
        let order = Mutex<[Int64]>([])
        let engine = try engine(store, in: dir) { progress in
            order.withLock { if $0.last != progress.downloadID { $0.append(progress.downloadID) } }
        }
        await engine.start()
        await engine.idle()

        #expect(order.withLock { $0 } == [highID, lowID])
        #expect(try visibleFiles(engine) == ["high priority.zip", "low.iso"])
        #expect(try Fixtures.sha256(engine.directory.appending(path: "high priority.zip")) == high.sha256)
        #expect(try Fixtures.sha256(engine.directory.appending(path: "low.iso")) == low.sha256)
        let records = try store.downloads()
        #expect(records.allSatisfy { $0.state == .completed })
        #expect(try store.segments(for: lowID).isEmpty)
    }

    /// A name the owner chose when adding wins over the server's, and the size is still learned,
    /// so progress and the space check work as for any download.
    @Test func aNameChosenWhenAddingIsKeptAndTheSizeStillLearned() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var options = RangeServer.Options()
        options.contentDisposition = #"attachment; filename="server.iso""#
        let served = try await serve(size: Self.mib, in: dir, options)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString, fileName: "../Mine.iso").id)
        #expect(try store.download(id)?.fileName == "Mine.iso")
        let engine = try engine(store, in: dir)
        await engine.start()
        #expect(try await waitFor { try store.download(id)?.state == .completed })
        let record = try #require(try store.download(id))
        #expect(record.fileName == "Mine.iso")
        #expect(record.totalBytes == Int64(Self.mib))
    }

    @Test func aFailedDownloadIsRecordedAndTheQueueGoesOn() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var missing = RangeServer.Options()
        missing.statusAfterProbe = 404
        let broken = try await serve(size: Self.mib, in: dir, missing)
        let good = try await serve(size: Self.mib, in: dir)
        defer { broken.server.stop(); good.server.stop() }

        let store = try Store.inMemory()
        let brokenID = try #require(try store.add(url: broken.url.absoluteString).id)
        let goodID = try #require(try store.add(url: good.url.absoluteString).id)
        let engine = try engine(store, in: dir)
        await engine.start()
        await engine.idle()

        let failed = try #require(try store.download(brokenID))
        #expect(failed.state == .failed)
        #expect(failed.lastError?.contains("404") == true)
        #expect(try store.download(goodID)?.state == .completed)
        #expect(try visibleFiles(engine) == ["file.bin"])
    }

    @Test func aFinishedFileGoesToTheOwnersFolderAndTheRecordKeepsIt() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let chosen = dir.appendingPathComponent("Chosen")
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        let served = try await serve(size: Self.mib, in: dir)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString).id)
        let bookmark = Data("chosen".utf8)
        let engine = try engine(store, in: dir, saveTarget: { .folder(chosen, bookmark: bookmark) })
        await engine.start()
        await engine.idle()
        let record = try #require(try store.download(id))
        #expect(record.state == .completed)
        #expect(try FileManager.default.contentsOfDirectory(atPath: chosen.path) == ["file.bin"])
        #expect(try Fixtures.sha256(chosen.appendingPathComponent("file.bin")) == served.sha256)
        #expect(try visibleFiles(engine).isEmpty)
        #expect(record.folder == bookmark)
        #expect(!record.folderMissed)
    }

    @Test func aFolderThatCannotBeFoundSendsTheFileToFerrysFolderAndSaysSo() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = try await serve(size: Self.mib, in: dir)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString).id)
        let engine = try engine(store, in: dir, saveTarget: { .unavailable })
        await engine.start()
        await engine.idle()
        let record = try #require(try store.download(id))
        #expect(record.state == .completed)
        #expect(try visibleFiles(engine) == ["file.bin"])
        #expect(record.folder == nil)
        #expect(record.folderMissed)
    }

    @Test func aFolderThatRefusesTheFileSendsItToFerrysFolderAndSaysSo() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = try await serve(size: Self.mib, in: dir)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString).id)
        // Resolved, but deleted before the file finished, as a folder removed in Files would be.
        let gone = dir.appendingPathComponent("Gone")
        let engine = try engine(store, in: dir, saveTarget: { .folder(gone, bookmark: Data("gone".utf8)) })
        await engine.start()
        await engine.idle()
        let record = try #require(try store.download(id))
        #expect(record.state == .completed)
        #expect(try Fixtures.sha256(engine.directory.appendingPathComponent("file.bin")) == served.sha256)
        #expect(record.folderMissed)
    }

    @Test func aSecondFileWithTheSameNameIsNumberedNotOverwritten() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = try await serve(size: Self.mib, in: dir)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        try store.add(url: served.url.absoluteString)
        try store.add(url: served.url.absoluteString)
        let engine = try engine(store, in: dir)
        await engine.start()
        await engine.idle()
        #expect(try visibleFiles(engine) == ["file 2.bin", "file.bin"])
    }

    @Test func stopLeavesTheDownloadQueuedAndStartResumesIt() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var slow = RangeServer.Options()
        slow.bytesPerSecond = 2 * Self.mib
        let served = try await serve(size: 24 * Self.mib, in: dir, slow)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString).id)
        let engine = try engine(store, in: dir)

        await engine.start()
        try await waitUntil(store, id, hasReceived: Int64(4 * Self.mib))
        await engine.stop()
        let paused = try #require(try store.download(id))
        #expect(paused.state == .queued)
        let saved = try #require(try store.checkpoint(for: id))
        #expect(saved.receivedBytes >= Int64(4 * Self.mib))
        // The incomplete file is hidden until it is done.
        #expect(try visibleFiles(engine).isEmpty)

        served.server.options.bytesPerSecond = nil
        await engine.start()
        await engine.idle()
        #expect(try store.download(id)?.state == .completed)
        #expect(try Fixtures.sha256(engine.directory.appending(path: "file.bin")) == served.sha256)
    }

    @Test func aHandedOffDownloadFinishesInTheSessionAndTheEngineCompletesIt() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var slow = RangeServer.Options()
        slow.bytesPerSecond = 2 * Self.mib
        let size = 40 * Self.mib + 11
        let served = try await serve(size: size, in: dir, slow)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString).id)
        let engine = try engine(store, in: dir)

        // What the app does on expiry: stop the engine, then hand the rest to the session.
        await engine.start()
        try await waitUntil(store, id, hasReceived: Int64(4 * Self.mib))
        await engine.stop()
        served.server.options.bytesPerSecond = nil
        let events = Mutex<[String]>([])
        let handoff = RangeHandoff(store: store, configuration: .ephemeral, partialFile: { engine.partialFile(for: $0) }) { event in
            events.withLock { $0.append(event) }
        }
        let chunks = try handoff.handOff(downloadID: id, url: served.url)
        #expect(chunks >= 2)
        await handoff.idle()
        #expect(try store.checkpoint(for: id)?.receivedBytes == Int64(size))
        #expect(events.withLock { $0.filter { $0.hasPrefix("handoff-chunk") }.count } == chunks)

        // Back in the foreground the engine finds every byte on disk and only finalises.
        await engine.start()
        await engine.idle()
        #expect(try store.download(id)?.state == .completed)
        #expect(try Fixtures.sha256(engine.directory.appending(path: "file.bin")) == served.sha256)
    }

    @Test func onReturnUnstartedChunksAreCancelledAndTransferringOnesKept() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var slow = RangeServer.Options()
        slow.bytesPerSecond = 2 * Self.mib
        let size = 24 * Self.mib
        let served = try await serve(size: size, in: dir, slow)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString).id)
        let engine = try engine(store, in: dir)
        await engine.start()
        try await waitUntil(store, id, hasReceived: Int64(2 * Self.mib))
        await engine.stop()

        // The engine's cancelled connections must be gone, or they count against the two.
        while served.server.seen.openBodies > 0 { try await Task.sleep(for: .milliseconds(10)) }
        // The server answers two chunks and leaves the rest unanswered, as deferred ones are.
        served.server.options.stallBeyond = 2
        let handoff = RangeHandoff(store: store, configuration: .ephemeral, partialFile: { engine.partialFile(for: $0) }, chunkSize: Int64(Self.mib))
        let chunks = try handoff.handOff(downloadID: id, url: served.url)
        try await Task.sleep(for: .milliseconds(300))
        let kept = await handoff.cancelUnstarted()
        #expect(kept >= 1 && kept <= 2, "kept \(kept) of \(chunks)")
        await handoff.idle()
        let afterHandoff = try #require(try store.checkpoint(for: id)).receivedBytes
        // The kept chunks landed; the cancelled ones were left for the engine.
        #expect(afterHandoff > Int64(2 * Self.mib))
        #expect(afterHandoff < Int64(size))
        #expect(chunks > kept)

        served.server.options.bytesPerSecond = nil
        served.server.options.stallBeyond = nil
        await engine.start()
        await engine.idle()
        #expect(try Fixtures.sha256(engine.directory.appending(path: "file.bin")) == served.sha256)
    }

    @Test func aChunkFromAChangedFileIsRefusedAndNotRecorded() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var slow = RangeServer.Options()
        slow.bytesPerSecond = 2 * Self.mib
        let served = try await serve(size: 24 * Self.mib, in: dir, slow)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString).id)
        let engine = try engine(store, in: dir)
        await engine.start()
        try await waitUntil(store, id, hasReceived: Int64(4 * Self.mib))
        await engine.stop()
        let before = try #require(try store.checkpoint(for: id))

        served.server.options.etag = "\"v2\""
        served.server.options.bytesPerSecond = nil
        let events = Mutex<[String]>([])
        let handoff = RangeHandoff(store: store, configuration: .ephemeral, partialFile: { engine.partialFile(for: $0) }) { event in
            events.withLock { $0.append(event) }
        }
        let chunks = try handoff.handOff(downloadID: id, url: served.url)
        await handoff.idle()
        #expect(try store.checkpoint(for: id) == before)
        // Refused on the status, before a byte of the new file reaches the partial one.
        let seen = events.withLock { $0 }
        #expect(seen.filter { $0.hasPrefix("handoff-refused") }.count == chunks)
        #expect(!seen.contains { $0.hasPrefix("handoff-write-failed") })
    }

    @Test func aCheckpointTheStoreRefusesIsReportedNotDropped() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var slow = RangeServer.Options()
        slow.bytesPerSecond = 2 * Self.mib
        let served = try await serve(size: 16 * Self.mib, in: dir, slow)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString).id)
        let events = Mutex<[String]>([])
        let downloads = dir.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        var options = DownloadEngine.Options()
        options.checkpointInterval = .milliseconds(20)
        let engine = DownloadEngine(store: store, directory: downloads, partials: dir.appendingPathComponent("Partials"), options: options, onEvent: { event in
            events.withLock { $0.append(event) }
        })

        await engine.start()
        try await waitUntil(store, id, hasReceived: Int64(Self.mib))
        // Removing the row makes every later segment insert break its foreign key.
        try store.remove(id: id)
        let deadline = ContinuousClock.now + .seconds(10)
        while events.withLock({ $0.isEmpty }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        await engine.stop()
        #expect(events.withLock { $0.first?.hasPrefix("checkpoint-save-failed id=\(id)") } == true)
    }

    private func waitUntil(_ store: Store, _ id: Int64, hasReceived bytes: Int64) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while (try store.checkpoint(for: id)?.receivedBytes ?? 0) < bytes {
            guard ContinuousClock.now < deadline else {
                Issue.record("download \(id) never reached \(bytes) bytes")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: - Checksum safety (PLAN.md Phase 3a, item 10)

    private let wrongSHA = String(repeating: "0", count: 64)

    @Test func aFileThatFailsItsChecksumNeverReachesTheVisibleFolder() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = try await serve(size: 3 * Self.mib, in: dir)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString, sha256: wrongSHA).id)
        let engine = try engine(store, in: dir)
        await engine.start()
        await engine.idle()

        let record = try #require(try store.download(id))
        #expect(record.state == .failed)
        #expect(record.lastError?.contains("checksumMismatch") == true)
        #expect(try visibleFiles(engine).isEmpty)
        #expect(FileManager.default.fileExists(atPath: engine.partialFile(for: id).path))
        #expect(!engine.partialFile(for: id).path.hasPrefix(engine.directory.path))
    }

    @Test func theCheckReportsHashedBytesUpToTheWholeFile() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let size = 9 * Self.mib + 3
        let served = try await serve(size: size, in: dir)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        try store.add(url: served.url.absoluteString, sha256: served.sha256)
        let checked = Mutex<[Int64]>([])
        let engine = try engine(store, in: dir) { progress in
            if let bytes = progress.checkedBytes { checked.withLock { $0.append(bytes) } }
        }
        await engine.start()
        await engine.idle()

        let seen = checked.withLock { $0 }
        #expect(seen.first == 0)
        #expect(seen.last == Int64(size))
        #expect(seen == seen.sorted())
        #expect(try visibleFiles(engine) == ["file.bin"])
    }

    @Test func keepAnywayMovesTheFileInButNeverCallsItVerified() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = try await serve(size: 2 * Self.mib, in: dir)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString, sha256: wrongSHA).id)
        let engine = try engine(store, in: dir)
        await engine.start()
        await engine.idle()

        let name = try await engine.keepUnverified(id)
        let record = try #require(try store.download(id))
        #expect(record.state == .completed)
        #expect(record.lastError?.contains("checksumMismatch") == true)
        #expect(try visibleFiles(engine) == [name])
        #expect(try Fixtures.sha256(engine.directory.appending(path: name)) == served.sha256)
        #expect(!FileManager.default.fileExists(atPath: engine.partialFile(for: id).path))
    }

    @Test func keepAnywayRefusesADownloadThatDidNotFailItsCheck() async throws {
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: "https://example.org/a.bin").id)
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let engine = try engine(store, in: dir)
        await #expect(throws: DownloadError.checksumNotMismatched) { try await engine.keepUnverified(id) }
    }

    @Test func downloadAgainDeletesTheUnverifiedFileAndFetchesEveryByte() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = try await serve(size: 2 * Self.mib, in: dir)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString, sha256: wrongSHA).id)
        let engine = try engine(store, in: dir)
        await engine.start()
        await engine.idle()

        try await engine.downloadAgain(id)
        let record = try #require(try store.download(id))
        #expect(record.state == .queued)
        #expect(record.lastError == nil)
        #expect(record.receivedBytes == 0)
        #expect(try store.segments(for: id).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: engine.partialFile(for: id).path))
    }

    @Test func partialFilesFromTheVisibleFolderMoveToThePrivateOne() throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let downloads = dir.appendingPathComponent("Downloads")
        let legacy = downloads.appendingPathComponent(".partial")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("half".utf8).write(to: legacy.appendingPathComponent("7"))

        let engine = try engine(try Store.inMemory(), in: dir)
        #expect(try Data(contentsOf: engine.partialFile(for: 7)) == Data("half".utf8))
        #expect(try visibleFiles(engine).isEmpty)
    }

    // MARK: - Unreachable servers and no network

    /// A port nothing listens on, so a connection is refused at once.
    private func refusingURL() async throws -> URL {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = try await serve(size: 1024, in: dir)
        served.server.stop()
        return served.url
    }

    private func waitFor(_ timeout: Duration = .seconds(10), _ condition: () throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if try condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try condition()
    }

    /// The engine says when a download ends, finished or failed for good (a checksum mismatch
    /// included), as written; a retry wait is not an end. Notifications hang on this (Phase 5).
    @Test func eachEndIsToldOnceAndARetryWaitIsNot() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var missing = RangeServer.Options()
        missing.statusAfterProbe = 404
        let good = try await serve(size: Self.mib, in: dir)
        let broken = try await serve(size: Self.mib, in: dir, missing)
        let mismatched = try await serve(size: Self.mib, in: dir)
        defer { good.server.stop(); broken.server.stop(); mismatched.server.stop() }
        let store = try Store.inMemory()
        let goodID = try #require(try store.add(url: good.url.absoluteString).id)
        let brokenID = try #require(try store.add(url: broken.url.absoluteString).id)
        let mismatchedID = try #require(try store.add(url: mismatched.url.absoluteString, sha256: wrongSHA).id)
        let waitingID = try #require(try store.add(url: try await refusingURL().absoluteString).id)
        let ends = Mutex<[Int64: NotificationRule.Kind]>([:])
        let engine = try engine(store, in: dir, retryDelays: [.seconds(3600)], onNotice: { record, kind in
            ends.withLock { ends in
                #expect(ends[record.id!] == nil, "told twice")
                #expect(record.state == (kind == .finished ? .completed : .failed))
                ends[record.id!] = kind
            }
        })
        await engine.start()
        await engine.idle()

        #expect(ends.withLock { $0 } == [goodID: .finished, brokenID: .needsAttention, mismatchedID: .needsAttention])
        #expect(try store.download(waitingID)?.state == .queued)
    }

    @Test func aServerThatIsDownWaitsInTheQueueInsteadOfFailing() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: try await refusingURL().absoluteString).id)
        let engine = try engine(store, in: dir, retryDelays: [.seconds(3600)])
        let before = Date()
        await engine.start()
        await engine.idle()

        let record = try #require(try store.download(id))
        #expect(record.state == .queued)
        #expect(record.autoRetries == 1)
        #expect(record.lastError != nil)
        let retryAt = try #require(record.retryAt)
        #expect(retryAt > before.addingTimeInterval(3500))
    }

    @Test func aDownloadFailsOnlyAfterItsLastRetryWait() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: try await refusingURL().absoluteString).id)
        let engine = try engine(store, in: dir, retryDelays: [.milliseconds(30), .milliseconds(30)])
        await engine.start()

        #expect(try await waitFor { try store.download(id)?.state == .failed })
        let record = try #require(try store.download(id))
        #expect(record.attempts == 3)
        #expect(record.retryAt == nil)
    }

    @Test func aServerThatComesBackFinishesTheDownloadAfterTheWait() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var options = RangeServer.Options()
        options.unavailableFirst = 1
        let served = try await serve(size: 2 * Self.mib, in: dir, options)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString).id)
        let engine = try engine(store, in: dir, retryDelays: [.milliseconds(50)])
        await engine.start()

        #expect(try await waitFor { try store.download(id)?.state == .completed })
        let record = try #require(try store.download(id))
        #expect(record.autoRetries == 0)
        #expect(record.retryAt == nil)
        #expect(try Fixtures.sha256(engine.directory.appending(path: "file.bin")) == served.sha256)
    }

    @Test func withoutANetworkTheQueueHoldsAndStartsWhenItReturns() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = try await serve(size: Self.mib, in: dir)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString).id)
        let engine = try engine(store, in: dir)
        await engine.setNetworkAvailable(false)
        await engine.start()
        try await Task.sleep(for: .milliseconds(200))
        #expect(try store.download(id)?.state == .queued)
        #expect(served.server.seen.requests == 0)

        await engine.setNetworkAvailable(true)
        #expect(try await waitFor { try store.download(id)?.state == .completed })
    }

    @Test func theNetworkReturningRetriesWaitingDownloadsAtOnce() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var options = RangeServer.Options()
        options.unavailableFirst = 1
        let served = try await serve(size: Self.mib, in: dir, options)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString).id)
        let engine = try engine(store, in: dir, retryDelays: [.seconds(3600)])
        await engine.start()
        await engine.idle()
        #expect(try store.download(id)?.retryAt != nil)

        await engine.setNetworkAvailable(false)
        await engine.setNetworkAvailable(true)
        #expect(try await waitFor { try store.download(id)?.state == .completed })
    }

    /// A start that arrives while a stop is still winding the queue down (the network dropping
    /// and returning, or Pause then Resume) runs once that stop is done instead of being lost.
    /// Stopping takes about 24 ms here, so the start arrives 5 ms into it.
    @Test func aStartDuringAStopRunsOnceTheStopIsDone() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var options = RangeServer.Options()
        options.firstAnswerDelay = 1
        let served = try await serve(size: Self.mib, in: dir, options)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString).id)
        let engine = try engine(store, in: dir)
        await engine.start()
        #expect(try await waitFor { served.server.seen.requests >= 1 })
        let stopping = Task { await engine.setNetworkAvailable(false) }
        try await Task.sleep(for: .milliseconds(5))
        await engine.setNetworkAvailable(true)
        await stopping.value
        #expect(try await waitFor(.seconds(15)) { try store.download(id)?.state == .completed })
    }

    /// The running download stays the running one through a dropped network: it is still listed
    /// under Downloading, and it resumes before anything that was waiting behind it.
    @Test func aDownloadCutOffByTheNetworkStaysActiveAndResumesFirst() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var options = RangeServer.Options()
        // Slow enough that the drop always lands mid-download, even under a loaded test run: a
        // first-answer delay alone let the whole file through before the drop (seen 2026-11-18).
        options.bytesPerSecond = 256 * 1024
        let served = try await serve(size: Self.mib, in: dir, options)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let first = try #require(try store.add(url: served.url.absoluteString).id)
        let engine = try engine(store, in: dir)
        await engine.start()
        #expect(try await waitFor { served.server.seen.requests >= 1 })
        let second = try #require(try store.add(url: served.url.absoluteString + "?second").id)
        await engine.setNetworkAvailable(false)
        let cutOff = try store.download(first)?.state
        #expect(cutOff == .active)
        #expect(try store.download(second)?.state == .queued)

        await engine.setNetworkAvailable(true)
        #expect(try await waitFor(.seconds(15)) { try store.download(second)?.state == .completed })
        // Order, not timing: the second is 1 MiB on loopback and can finish within one poll.
        let firstDone = try #require(try store.download(first)?.finishedAt)
        let secondDone = try #require(try store.download(second)?.finishedAt)
        #expect(firstDone <= secondDone)
    }

    @Test func onlyFailuresThatMayPassAreRetried() {
        #expect(DownloadEngine.mayPass(URLError(.notConnectedToInternet)))
        #expect(DownloadEngine.mayPass(URLError(.cannotConnectToHost)))
        #expect(DownloadEngine.mayPass(DownloadError.httpStatus(503)))
        #expect(!DownloadEngine.mayPass(DownloadError.httpStatus(404)))
        #expect(!DownloadEngine.mayPass(DownloadError.httpStatus(403)))
        #expect(!DownloadEngine.mayPass(DownloadError.checksumMismatch(expected: "a", actual: "b")))
        #expect(!DownloadEngine.mayPass(URLError(.badURL)))
    }

    // MARK: - Disk space

    @Test func aFileThatDoesNotFitStopsBeforeFetchingAndRetryFetchesItOnceThereIsRoom() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = try await serve(size: 2 * Self.mib, in: dir)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString).id)
        let free = Mutex<Int64>(Int64(Self.mib))
        let engine = try engine(store, in: dir, freeSpace: { _ in free.withLock { $0 } })
        await engine.start()

        #expect(try await waitFor { try store.download(id)?.state == .failed })
        let failed = try #require(try store.download(id))
        // It says how much more room the file needs: 2 MiB less the 1 MiB free.
        #expect(failed.lastError == "notEnoughSpace(needed: \(Self.mib))")
        // A full disk is not a fault that passes on its own, so no automatic retry is set.
        #expect(failed.retryAt == nil)
        #expect(try visibleFiles(engine).isEmpty)
        // Only the probe reached the server; no body was fetched into a disk without room.
        #expect(served.server.seen.requests == 1)

        free.withLock { $0 = Int64(100 * Self.mib) }
        try store.update(id) {
            $0.state = .queued
            $0.lastError = nil
        }
        await engine.start()
        #expect(try await waitFor { try store.download(id)?.state == .completed })
        #expect(try Fixtures.sha256(engine.directory.appending(path: "file.bin")) == served.sha256)
    }

    @Test func oneWaitingForRoomStaysInUpNextUntilItFitsThenStartsByItself() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = try await serve(size: 2 * Self.mib, in: dir)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString, waitsForRoom: true).id)
        let free = Mutex<Int64>(Int64(Self.mib))
        let notices = Mutex<[NotificationRule.Kind]>([])
        let engine = try engine(store, in: dir, freeSpace: { _ in free.withLock { $0 } },
                                onNotice: { _, kind in notices.withLock { $0.append(kind) } })
        await engine.start()
        await engine.idle()

        // It learned its size and went back to wait, without failing or fetching the body.
        let waiting = try #require(try store.download(id))
        #expect(waiting.state == .queued)
        #expect(waiting.lastError == nil)
        #expect(waiting.totalBytes == Int64(2 * Self.mib))
        #expect(served.server.seen.requests == 1)
        // Asked again with the disk still full, it is passed over: no new request.
        await engine.start()
        await engine.idle()
        #expect(served.server.seen.requests == 1)

        #expect(notices.withLock { $0 }.isEmpty, "waiting said something")

        free.withLock { $0 = Int64(100 * Self.mib) }
        await engine.start()
        #expect(try await waitFor { try store.download(id)?.state == .completed })
        #expect(try Fixtures.sha256(engine.directory.appending(path: "file.bin")) == served.sha256)
        // Starting once there was room is told, so a notification can say it (PLAN.md Phase 3b).
        #expect(notices.withLock { $0 } == [.startedWithRoom, .finished])
    }

    // MARK: - Start later

    @Test func aDownloadSetToStartLaterWaitsForItsTimeThenStartsByItself() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = try await serve(size: Self.mib, in: dir)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let at = Date().addingTimeInterval(2)
        let id = try #require(try store.add(url: served.url.absoluteString, startAfter: at).id)
        let engine = try engine(store, in: dir)
        await engine.start()
        await engine.idle()
        #expect(served.server.seen.requests == 0, "it reached the server before its time")
        #expect(try store.download(id)?.state == .queued)

        // Nothing else asks the queue to run: the engine wakes for the time on its own.
        #expect(try await waitFor(.seconds(10)) { try store.download(id)?.state == .completed })
        let started = try #require(try store.download(id)?.startedAt)
        #expect(started >= at)
    }

    @Test func runNowStartsAScheduledDownloadAtOnceAndForgetsItsTime() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let served = try await serve(size: Self.mib, in: dir)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString, startAfter: Date().addingTimeInterval(3600)).id)
        let engine = try engine(store, in: dir)
        await engine.start()
        await engine.idle()
        #expect(served.server.seen.requests == 0)

        try await engine.runNow(id) { _ in }
        #expect(try await waitFor { try store.download(id)?.state == .completed })
        #expect(try store.download(id)?.startAfter == nil)
    }

    @Test func aStartTimeInThePastIsNotKept() throws {
        let store = try Store.inMemory()
        let record = try store.add(url: "https://example.com/a.iso", startAfter: Date().addingTimeInterval(-60))
        #expect(record.startAfter == nil)
    }

    // MARK: - Start later with Ferry closed

    @Test func aScheduledDownloadIsPreparedThenHandedOffToStartAtItsTime() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let size = 4 * Self.mib
        let served = try await serve(size: size, in: dir)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let at = Date().addingTimeInterval(3600)
        let id = try #require(try store.add(url: served.url.absoluteString, startAfter: at).id)
        let engine = try engine(store, in: dir)

        // Prepared: the file at full size and a checkpoint of empty ranges, and no body fetched.
        let checkpoint = try #require(try await engine.prepareForLater(id))
        #expect(checkpoint.length == Int64(size))
        #expect(checkpoint.receivedBytes == 0)
        #expect(try store.download(id)?.totalBytes == Int64(size))
        #expect(served.server.seen.requests == 1)
        // Asked again, it reuses what it made rather than asking the server.
        #expect(try await engine.prepareForLater(id) == checkpoint)
        #expect(served.server.seen.requests == 1)

        let handoff = RangeHandoff(store: store, configuration: .ephemeral, partialFile: { engine.partialFile(for: $0) }, chunkSize: Int64(Self.mib))
        await engine.lend([id])
        #expect(try handoff.handOff(downloadID: id, url: served.url, earliestBegin: at, cellular: false) == 4)
        // Every chunk carries the time; a foreground session runs them at once regardless.
        #expect(await handoff.beginDates().allSatisfy { $0 == at })
        await handoff.idle()

        // Lent, the engine leaves it alone even once its time has come.
        try store.update(id) { $0.startAfter = Date().addingTimeInterval(-1) }
        await engine.start()
        await engine.idle()
        #expect(try store.download(id)?.state == .queued)
        // Taken back, it finds every byte on disk and only finalises.
        await engine.takeBack()
        #expect(try await waitFor { try store.download(id)?.state == .completed })
        // iOS's time fetching it counts, measured from the chunks themselves.
        let active = try #require(try store.download(id)?.activeSeconds)
        #expect(active > 0)
        #expect(active < 30)
        #expect(try Fixtures.sha256(engine.directory.appending(path: "file.bin")) == served.sha256)
    }

    @Test func onlyAScheduledDownloadIsPrepared() async throws {
        let store = try Store.inMemory()
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = try #require(try store.add(url: "https://example.invalid/a.iso").id)
        let engine = try engine(store, in: dir)
        #expect(try await engine.prepareForLater(id) == nil)
    }

    // MARK: - Time downloading

    @Test func timeDownloadingLeavesOutAPause() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var slow = RangeServer.Options()
        slow.bytesPerSecond = 4 * Self.mib
        let served = try await serve(size: 8 * Self.mib, in: dir, slow)
        defer { served.server.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: served.url.absoluteString).id)
        let engine = try engine(store, in: dir)
        let began = Date()
        await engine.start()
        try await waitUntil(store, id, hasReceived: Int64(Self.mib))
        try await engine.halt(id) { $0.state = .paused }
        // Three seconds paused, which must not count.
        try await Task.sleep(for: .seconds(3))
        try await engine.runNow(id) { _ in }
        #expect(try await waitFor(.seconds(20)) { try store.download(id)?.state == .completed })
        let wall = Date().timeIntervalSince(began)
        let active = try #require(try store.download(id)?.activeSeconds)
        #expect(active > 0.5)
        #expect(active < wall - 2.5, "counted \(active) s of \(wall) s, the pause included")
    }
}
