import Foundation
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

    private func engine(_ store: Store, in dir: URL, onProgress: @escaping @Sendable (DownloadEngine.Progress) -> Void = { _ in }) throws -> DownloadEngine {
        let downloads = dir.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        var options = DownloadEngine.Options()
        options.connections = 4
        options.retryBaseDelay = .milliseconds(10)
        options.checkpointInterval = .milliseconds(20)
        return DownloadEngine(store: store, directory: downloads, options: options, onProgress: onProgress)
    }

    private func visibleFiles(_ engine: DownloadEngine) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: engine.directory.path).filter { !$0.hasPrefix(".") }.sorted()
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
        let engine = DownloadEngine(store: store, directory: downloads, options: options, onEvent: { event in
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
}
