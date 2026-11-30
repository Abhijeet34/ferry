import CryptoKit
import FerryKit
import Foundation
import Synchronization
import Testing
@testable import FerryTorrent

/// The torrent engine against a seeder on loopback with discovery off: the magnet's x.pe peer
/// hint is the only way the engine can find it, so a pass means the whole path ran.
@Suite("Torrent engine", .serialized)
struct TorrentEngineTests {
    private struct Seed {
        let root: URL
        let seeder: TorrentSession
        let magnet: String
        let payload: Data
    }

    /// `upload` caps the seeder in bytes a second, so a test can act mid-download.
    private func seed(bytes: Int = 4 << 20, name: String = "payload.bin", upload: Int = 0) async throws -> Seed {
        let root = FileManager.default.temporaryDirectory.appending(path: "ferry-te-\(UUID().uuidString)")
        let seedDir = root.appending(path: "seed")
        try FileManager.default.createDirectory(at: seedDir, withIntermediateDirectories: true)
        var payload = Data(count: bytes)
        payload.withUnsafeMutableBytes { buffer in
            var rng = SystemRandomNumberGenerator()
            for i in 0..<buffer.count { buffer[i] = UInt8.random(in: 0...255, using: &rng) }
        }
        let source = seedDir.appending(path: name)
        try payload.write(to: source)
        let torrent = root.appending(path: "seed.torrent")
        try TorrentSession.createTorrent(file: source.path, output: torrent.path)
        let seeder = try TorrentSession(listen: "127.0.0.1:0", discovery: false)
        seeder.setRateLimits(upload: upload, download: 0)
        let id = try seeder.addTorrentFile(torrent.path, savePath: seedDir.path)
        try await waitUntil(seconds: 30) { seeder.status(id)?.isSeeding == true }
        let magnet = try TorrentSession.magnet(forTorrent: torrent.path) + "&x.pe=127.0.0.1:\(seeder.listenPort)"
        return Seed(root: root, seeder: seeder, magnet: magnet, payload: payload)
    }

    private func engine(_ store: Store, in root: URL, onNotice: @escaping @Sendable (DownloadRecord, NotificationRule.Kind) -> Void = { _, _ in }) throws -> TorrentEngine {
        let downloads = root.appending(path: "Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        return try TorrentEngine(store: store, directory: downloads, partials: root.appending(path: "Partial"),
                                 listen: "127.0.0.1:0", discovery: false, onNotice: onNotice)
    }

    @Test func aMagnetInTheQueueDownloadsFromAPeerAndFinishesInTheFolder() async throws {
        // 4 MiB at 1 MiB a second: unthrottled on loopback it finished inside the first beat,
        // before a beat could count the seeder.
        let seed = try await seed(upload: 1 << 20)
        defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: seed.magnet).id)
        let engine = try engine(store, in: seed.root)
        await engine.start()
        var sawPeer = false
        try await waitUntil(seconds: 60) {
            let row = try? store.download(id)
            sawPeer = sawPeer || (row?.peers ?? 0) > 0
            return row?.state == .completed
        }

        let record = try #require(try store.download(id))
        #expect(record.fileName == "payload.bin")
        #expect(record.infoHash == (try TorrentSession.parse(magnet: seed.magnet)).infoHash)
        #expect(sawPeer, "the row never counted the seeder")
        #expect(record.peers == 0, "a finished torrent still counts peers")
        #expect(record.totalBytes == Int64(seed.payload.count))
        let file = engine.directory.appending(path: "payload.bin")
        #expect(SHA256.hash(data: try Data(contentsOf: file)) == SHA256.hash(data: seed.payload))
        #expect(!FileManager.default.fileExists(atPath: engine.partialFolder(for: id).path), "the partial folder stayed")
        #expect(await engine.runningIDs.isEmpty)
    }

    /// The engine says when a torrent ends, finished or failed, as written (PLAN.md Phase 5).
    @Test func eachTorrentsEndIsToldOnce() async throws {
        let seed = try await seed(upload: 1 << 20)
        defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: seed.magnet).id)
        let broken = try #require(try store.add(url: "magnet:?xt=urn:btih:nothash").id)
        let ends = Mutex<[Int64: [DownloadRecord.State]]>([:])
        let engine = try engine(store, in: seed.root) { record, kind in
            #expect(kind == (record.state == .completed ? .finished : .needsAttention))
            ends.withLock { $0[record.id!, default: []].append(record.state) }
        }
        await engine.start()
        try await waitUntil(seconds: 60) { (try? store.download(id))?.state == .completed }
        for _ in 0..<3 { await engine.tick() }

        #expect(ends.withLock { $0 } == [id: [.completed], broken: [.failed]])
    }

    @Test func pauseKeepsWhatArrivedAndResumeFinishes() async throws {
        // 8 MiB at 2 MiB a second: about 4 s, so the pause lands with the file part-way.
        let seed = try await seed(bytes: 8 << 20, upload: 2 << 20)
        defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: seed.magnet).id)
        let engine = try engine(store, in: seed.root)
        await engine.start()
        try await waitUntil(seconds: 30) { ((try? store.download(id))?.receivedBytes ?? 0) > 0 }
        try await engine.halt([id]) { $0.state = .paused }
        let paused = try #require(try store.download(id))
        #expect(paused.state == .paused)
        #expect(paused.receivedBytes < Int64(seed.payload.count), "it finished before the pause")
        #expect(await engine.runningIDs.isEmpty)
        let kept = try FileManager.default.attributesOfItem(atPath: engine.partialFolder(for: id).appending(path: "payload.bin").path)
        #expect((kept[.size] as? Int64 ?? 0) > 0, "the pause dropped what arrived")

        try store.update(id) { $0.state = .queued }
        await engine.start()
        try await waitUntil(seconds: 60) { (try? store.download(id))?.state == .completed }
        let file = engine.directory.appending(path: "payload.bin")
        #expect(SHA256.hash(data: try Data(contentsOf: file)) == SHA256.hash(data: seed.payload))
    }

    /// A restart trusts the resume data a pause saved instead of checking every piece again.
    /// The partial file is zeroed after the pause: checked again it would hold no valid piece,
    /// so bytes counted at once can only have come from the resume data.
    @Test func aPausedTorrentResumesInANewSessionWithoutACheck() async throws {
        let seed = try await seed(bytes: 8 << 20, upload: 2 << 20)
        defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: seed.magnet).id)
        var first: TorrentEngine? = try engine(store, in: seed.root)
        await first!.start()
        try await waitUntil(seconds: 30) { ((try? store.download(id))?.receivedBytes ?? 0) >= 2 << 20 }
        try await first!.halt([id]) { $0.state = .paused }
        let paused = try #require(try store.download(id)).receivedBytes
        #expect(FileManager.default.fileExists(atPath: first!.resumeFile(for: id).path), "the pause saved no resume data")
        first = nil
        // The seeder sends almost nothing from here, so what the row counts is what was trusted.
        seed.seeder.setRateLimits(upload: 1, download: 0)
        let partial = try #require(FileManager.default.enumerator(at: seed.root.appending(path: "Partial/t\(id)"), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.first { $0.lastPathComponent == "payload.bin" })
        let size = try #require(try FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? Int)
        try Data(count: size).write(to: partial)

        try store.update(id) { $0.state = .queued; $0.receivedBytes = 0 }
        let second = try engine(store, in: seed.root)
        await second.start()
        // Resume data vouches for whole pieces, and the last count also had blocks of one not yet
        // complete: it failed 1 run in 6 at >= paused, 2,981,888 trusted against 3,047,424 counted
        // (2026-11-30). A check of the zeroed file would trust nothing, so most of it is the proof.
        try await waitUntil(seconds: 10) { ((try? store.download(id))?.receivedBytes ?? 0) >= paused - (1 << 20) }
        try await second.halt([id]) { $0.state = .paused }
    }

    /// Resume data that cannot be read costs a check of the files, never the download.
    @Test func unreadableResumeDataFallsBackToTheMagnet() async throws {
        let seed = try await seed(upload: 1 << 20)
        defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: seed.magnet).id)
        let events = Mutex<[String]>([])
        let downloads = seed.root.appending(path: "Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let engine = try TorrentEngine(store: store, directory: downloads, partials: seed.root.appending(path: "Partial"),
                                       listen: "127.0.0.1:0", discovery: false,
                                       onEvent: { event in events.withLock { $0.append(event) } })
        let resume = engine.resumeFile(for: id)
        try FileManager.default.createDirectory(at: resume.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not bencoded".utf8).write(to: resume)
        await engine.start()
        try await waitUntil(seconds: 60) { (try? store.download(id))?.state == .completed }
        #expect(events.withLock { $0.contains { $0.hasPrefix("torrent-resume-unreadable id=\(id)") } })
        let file = downloads.appending(path: "payload.bin")
        #expect(SHA256.hash(data: try Data(contentsOf: file)) == SHA256.hash(data: seed.payload))
    }

    /// A skipped file is never fetched, and the row counts only the chosen ones.
    @Test func onlyTheChosenFilesAreFetchedAndPlaced() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ferry-te-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }  // best effort: a temporary fixture
        let folder = root.appending(path: "seed/pack")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var payloads: [String: Data] = [:]
        for (name, size) in [("a.bin", 2 << 20), ("b.bin", 2 << 20), ("c.bin", 1 << 20)] {
            let data = Data((0..<size).map { _ in UInt8.random(in: 0...255) })
            try data.write(to: folder.appending(path: name))
            payloads[name] = data
        }
        let torrent = root.appending(path: "pack.torrent")
        try TorrentSession.createTorrent(file: folder.path, output: torrent.path)
        let seeder = try TorrentSession(listen: "127.0.0.1:0", discovery: false)
        seeder.setRateLimits(upload: 1 << 20, download: 0)
        let seeding = try seeder.addTorrentFile(torrent.path, savePath: root.appending(path: "seed").path)
        try await waitUntil(seconds: 30) { seeder.status(seeding)?.isSeeding == true }

        let listed = try TorrentSession.files(ofTorrent: torrent.path)
        #expect(listed.map(\.path) == ["pack/a.bin", "pack/b.bin", "pack/c.bin"])
        let store = try Store.inMemory()
        let engine = try engine(store, in: root)
        let admitted = try TorrentFiles.admit(torrent, into: engine.library)
        let id = try #require(try store.add(url: admitted.magnet + "&x.pe=127.0.0.1:\(seeder.listenPort)").id)
        await #expect(throws: TorrentFailure.self) { try await engine.choose(id, wanted: [false, false, false]) }
        try await engine.choose(id, wanted: [true, false, true])
        await engine.start()
        try await waitUntil(seconds: 60) { (try? store.download(id))?.state == .completed }

        let record = try #require(try store.download(id))
        #expect(record.totalBytes == 3 << 20, "the row counted skipped bytes")
        let placed = engine.directory.appending(path: "pack")
        #expect(try Data(contentsOf: placed.appending(path: "a.bin")) == payloads["a.bin"])
        #expect(try Data(contentsOf: placed.appending(path: "c.bin")) == payloads["c.bin"])
        let skipped = (try? FileManager.default.attributesOfItem(atPath: placed.appending(path: "b.bin").path)[.size] as? Int) ?? 0
        #expect(skipped < 2 << 20, "the skipped file arrived whole")
        #expect(engine.wanted(id) == nil, "the choice outlived the finished torrent")
    }

    /// A finished torrent is shared from where it was placed until it has sent its size, then
    /// stops and says so in its row. The first seeder leaves, so the second client can only be
    /// fed by Ferry.
    @Test func aFinishedTorrentIsSharedUntilItHasSentItsSize() async throws {
        let seed = try await seed(upload: 1 << 20)
        defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: seed.magnet).id)
        let downloads = seed.root.appending(path: "Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let engine = try TorrentEngine(store: store, directory: downloads, partials: seed.root.appending(path: "Partial"),
                                       listen: "127.0.0.1:0", discovery: false, seedGoal: { 1 })
        await engine.start()
        try await waitUntil(seconds: 60) { (try? store.download(id))?.state == .completed }
        #expect(try store.download(id)?.seedGoal == 1)
        for _ in 0..<50 where await engine.seedingIDs != [id] { try await Task.sleep(for: .milliseconds(100)) }
        #expect(await engine.seedingIDs == [id], "the finished torrent was not shared")
        _ = seed.seeder.remove(0, deleteFiles: false)

        let client = try TorrentSession(listen: "127.0.0.1:0", discovery: false)
        let clientDir = seed.root.appending(path: "client")
        try FileManager.default.createDirectory(at: clientDir, withIntermediateDirectories: true)
        let magnet = seed.magnet.replacing(/x\.pe=[^&]+/, with: "x.pe=127.0.0.1:\(engine.listenPort)")
        let fetched = try client.addMagnet(magnet, savePath: clientDir.path)
        try await waitUntil(seconds: 60) { client.status(fetched)?.isSeeding == true }
        let copy = try Data(contentsOf: clientDir.appending(path: "payload.bin"))
        #expect(SHA256.hash(data: copy) == SHA256.hash(data: seed.payload), "Ferry shared something other than the file")

        try await waitUntil(seconds: 10) { (try? store.download(id))?.seedGoal == nil }
        let record = try #require(try store.download(id))
        #expect(record.uploadedBytes >= Int64(seed.payload.count))
        #expect(await engine.seedingIDs.isEmpty, "it kept sharing past its goal")
        #expect(!FileManager.default.fileExists(atPath: engine.resumeFile(for: id).path))
        // The file stays where it was placed: sharing never moves or deletes it.
        #expect(FileManager.default.fileExists(atPath: downloads.appending(path: "payload.bin").path))
    }

    /// While sharing is not allowed (on cellular, say) nothing is shared, and the goal waits.
    /// The choice made in Add wins over Settings' when the torrent finishes: Off there means it
    /// is not shared with Settings sharing, and a goal there shares it with Settings off.
    @Test func theChoiceInAddWinsOverSettingsWhenATorrentFinishes() async throws {
        for (chosen, setting, shared) in [(DownloadRecord.notShared, 1.0 as Double?, false), (2.0, nil, true)] {
            let seed = try await seed(upload: 1 << 20)
            defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
            let store = try Store.inMemory()
            let id = try #require(try store.add(url: seed.magnet).id)
            try store.update(id) { $0.seedGoal = chosen }
            let downloads = seed.root.appending(path: "Downloads")
            try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
            let engine = try TorrentEngine(store: store, directory: downloads, partials: seed.root.appending(path: "Partial"),
                                           listen: "127.0.0.1:0", discovery: false, seedGoal: { setting })
            await engine.start()
            try await waitUntil(seconds: 60) { (try? store.download(id))?.state == .completed }
            for _ in 0..<20 where await engine.seedingIDs.isEmpty == shared { try await Task.sleep(for: .milliseconds(100)) }
            #expect(await engine.seedingIDs == (shared ? [id] : []), "chosen \(chosen) with Settings at \(String(describing: setting))")
            #expect(try store.download(id)?.seedGoal == (shared ? chosen : nil))
            if shared { await engine.stopSharing([id]) }
        }
    }

    /// A torrent set to start later waits for its time with the engine running, then starts by
    /// itself: the beat keeps going while it waits.
    @Test func aScheduledTorrentStartsAtItsTimeAndNotBefore() async throws {
        let seed = try await seed(upload: 1 << 20)
        defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: seed.magnet, startAfter: Date().addingTimeInterval(3)).id)
        let engine = try engine(store, in: seed.root)
        await engine.start()
        #expect(await engine.runningIDs.isEmpty, "a torrent started before its time")
        try await Task.sleep(for: .seconds(1))
        #expect(await engine.runningIDs.isEmpty, "a torrent started before its time")
        try await waitUntil(seconds: 10) { (try? store.download(id))?.state == .active || (try? store.download(id))?.state == .completed }
        try await waitUntil(seconds: 60) { (try? store.download(id))?.state == .completed }
    }

    /// A magnet's file list comes from a peer before the torrent is queued, with no file data
    /// fetched; it is kept, so asking again needs no peer, and with no peer it gives up in time.
    @Test func aMagnetsFileListIsFetchedWithoutDownloadingIt() async throws {
        let seed = try await seed(bytes: 4 << 20, upload: 1 << 20)
        defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
        let store = try Store.inMemory()
        let engine = try engine(store, in: seed.root)
        let counted = Mutex(0)
        let kept = try await engine.fetchMetadata(magnet: seed.magnet) { n in counted.withLock { $0 = max($0, n) } }
        let files = try TorrentSession.files(ofTorrent: kept.path)
        #expect(files.map(\.path) == ["payload.bin"])
        #expect(files.first?.size == 4 << 20)
        let partials = seed.root.appending(path: "Partial")
        let written = (FileManager.default.enumerator(at: partials, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
            .filter { $0.lastPathComponent == "payload.bin" }
        #expect(written.isEmpty, "fetching the file list wrote the file")
        #expect(!FileManager.default.fileExists(atPath: partials.appending(path: "metadata-\(try TorrentSession.parse(magnet: seed.magnet).infoHash)").path))

        // The queued magnet starts from the kept file and arrives whole.
        let id = try #require(try store.add(url: seed.magnet).id)
        await engine.start()
        try await waitUntil(seconds: 60) { (try? store.download(id))?.state == .completed }
        let name = try #require(try store.download(id)?.fileName)
        let file = seed.root.appending(path: "Downloads").appending(path: name)
        #expect(SHA256.hash(data: try Data(contentsOf: file)) == SHA256.hash(data: seed.payload))

        seed.seeder.setRateLimits(upload: 1, download: 0)
        let again = try await engine.fetchMetadata(magnet: seed.magnet, timeout: .seconds(1)) { _ in }
        #expect(again == kept)

        let nobody = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Nobody.bin"
        await #expect(throws: TorrentError.self) {
            try await engine.fetchMetadata(magnet: nobody, timeout: .seconds(2)) { _ in }
        }
    }

    /// Download tapped while Add still fetches the file list: the queue's torrent takes over, and
    /// the fetch ending does not take the download with it.
    @Test func aDownloadStartedMidFetchIsNotTakenByTheFetchEnding() async throws {
        let seed = try await seed(bytes: 4 << 20, upload: 1 << 20)
        defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
        // The seeder sends almost nothing, so the fetch is still running when the download starts.
        seed.seeder.setRateLimits(upload: 1, download: 0)
        let store = try Store.inMemory()
        let engine = try engine(store, in: seed.root)
        let fetch = Task { try await engine.fetchMetadata(magnet: seed.magnet, timeout: .seconds(30)) { _ in } }
        try await Task.sleep(for: .seconds(1))
        let id = try #require(try store.add(url: seed.magnet).id)
        await engine.start()
        #expect(await engine.runningIDs == [id])
        fetch.cancel()
        _ = try? await fetch.value
        seed.seeder.setRateLimits(upload: 1 << 20, download: 0)
        try await waitUntil(seconds: 60) { (try? store.download(id))?.state == .completed }
    }

    @Test func sharingWaitsWhileItIsNotAllowed() async throws {
        let seed = try await seed(upload: 1 << 20)
        defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: seed.magnet).id)
        let allowed = Mutex(true)
        let downloads = seed.root.appending(path: "Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let engine = try TorrentEngine(store: store, directory: downloads, partials: seed.root.appending(path: "Partial"),
                                       listen: "127.0.0.1:0", discovery: false, seedGoal: { 0 },
                                       seedingAllowed: { allowed.withLock { $0 } })
        await engine.start()
        try await waitUntil(seconds: 60) { (try? store.download(id))?.state == .completed }
        for _ in 0..<50 where await engine.seedingIDs != [id] { try await Task.sleep(for: .milliseconds(100)) }
        #expect(await engine.seedingIDs == [id], "the finished torrent was not shared")
        allowed.withLock { $0 = false }
        await engine.tick()
        #expect(await engine.seedingIDs.isEmpty)
        #expect(try store.download(id)?.seedGoal == 0, "the goal was dropped while sharing waited")
        allowed.withLock { $0 = true }
        await engine.tick()
        #expect(await engine.seedingIDs == [id])
        await engine.stopSharing([id])
        #expect(await engine.seedingIDs.isEmpty)
        #expect(try store.download(id)?.seedGoal == nil)
    }

    /// The extra list joins below the torrent's own trackers, and one that never answers says so
    /// while the torrent still downloads from its peer.
    @Test func anExtraTrackerThatNeverAnswersShowsAsNotAnswering() async throws {
        let seed = try await seed(upload: 512 << 10)
        defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: seed.magnet).id)
        let dead = "http://127.0.0.1:9/announce"
        let downloads = seed.root.appending(path: "Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let engine = try TorrentEngine(store: store, directory: downloads, partials: seed.root.appending(path: "Partial"),
                                       listen: "127.0.0.1:0", discovery: false, extraTrackers: { [dead] })
        await engine.start()
        var tracker: TrackerInfo?
        for _ in 0..<100 {
            tracker = await engine.trackers(id)?.first { $0.url == dead }
            if tracker?.state == .notAnswering { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(tracker?.tier == TrackerList.tier)
        #expect(tracker?.state == .notAnswering, "\(String(describing: tracker))")
        #expect(tracker?.message.isEmpty == false, "a dead tracker gave no reason")
        try await waitUntil(seconds: 60) { (try? store.download(id))?.state == .completed }
    }

    /// While the queue holds (cellular with it off, no connection, Low Power Mode) a running
    /// torrent goes back to wait, keeping what arrived, and carries on when the hold ends.
    @Test func aTorrentWaitsWhileTheQueueHolds() async throws {
        let seed = try await seed(bytes: 8 << 20, upload: 2 << 20)
        defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: seed.magnet).id)
        let engine = try engine(store, in: seed.root)
        await engine.start()
        try await waitUntil(seconds: 30) { ((try? store.download(id))?.receivedBytes ?? 0) > 0 }
        await engine.setHold(.waitingForWiFi)
        #expect(await engine.runningIDs.isEmpty, "a torrent ran on cellular with cellular off")
        let waiting = try #require(try store.download(id))
        #expect(waiting.state == .queued)
        #expect(waiting.receivedBytes > 0)
        await engine.start()
        #expect(await engine.runningIDs.isEmpty, "a start while held ran the torrent")
        await engine.setHold(nil)
        #expect(await engine.runningIDs == [id])
        try await waitUntil(seconds: 60) { (try? store.download(id))?.state == .completed }
    }

    /// Leaving Ferry with no keep-alive: a running torrent steps back into the queue with what it
    /// has and its resume data, a shared one stops, and both carry on on return. Before, they ran
    /// on into a suspended store, which refused every write (simulator, 2026-11-30).
    @Test func torrentsStepAsideWhileFerryIsAwayAndCarryOnAfter() async throws {
        let seed = try await seed(bytes: 8 << 20, upload: 2 << 20)
        defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: seed.magnet).id)
        let engine = try engine(store, in: seed.root)
        await engine.start()
        try await waitUntil(seconds: 30) { ((try? store.download(id))?.receivedBytes ?? 0) > 0 }
        await engine.setAway(true)
        #expect(await engine.runningIDs.isEmpty, "a torrent kept running with Ferry away")
        let waiting = try #require(try store.download(id))
        #expect(waiting.state == .queued)
        #expect(waiting.receivedBytes > 0)
        #expect(FileManager.default.fileExists(atPath: engine.resumeFile(for: id).path), "no resume data was kept")
        await engine.start()
        #expect(await engine.runningIDs.isEmpty, "a start while away ran the torrent")
        await engine.setAway(false)
        #expect(await engine.runningIDs == [id])
        try await waitUntil(seconds: 60) { (try? store.download(id))?.state == .completed }
    }

    @Test func sharingStopsWhileFerryIsAway() async throws {
        let seed = try await seed(upload: 1 << 20)
        defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: seed.magnet).id)
        let downloads = seed.root.appending(path: "Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let engine = try TorrentEngine(store: store, directory: downloads, partials: seed.root.appending(path: "Partial"),
                                       listen: "127.0.0.1:0", discovery: false, seedGoal: { 0 })
        await engine.start()
        try await waitUntil(seconds: 60) { (try? store.download(id))?.state == .completed }
        for _ in 0..<50 where await engine.seedingIDs != [id] { try await Task.sleep(for: .milliseconds(100)) }
        #expect(await engine.seedingIDs == [id], "the finished torrent was not shared")
        await engine.setAway(true)
        #expect(await engine.seedingIDs.isEmpty, "sharing went on with Ferry away")
        #expect(try store.download(id)?.seedGoal == 0, "the goal was dropped while away")
        await engine.setAway(false)
        #expect(await engine.seedingIDs == [id])
        await engine.stopSharing([id])
    }

    /// LSD, UPnP and NAT-PMP start off, since they prompt for Local Network access; the switch
    /// turns them on, and an engine that may not use discovery never does, even with a torrent.
    @Test func localDiscoveryWaitsToBeTurnedOn() async throws {
        let session = try TorrentSession(listen: "127.0.0.1:0", discovery: false)
        #expect(!session.localDiscovery)
        session.localDiscovery = true
        #expect(session.localDiscovery)
        session.localDiscovery = false
        #expect(!session.localDiscovery)

        let seed = try await seed(upload: 1 << 20)
        defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: seed.magnet).id)
        let engine = try engine(store, in: seed.root)
        await engine.start()
        #expect(await engine.runningIDs == [id])
        #expect(await !engine.localDiscovery, "an engine without discovery reached the local network")
        try await engine.halt([id]) { $0.state = .paused }
    }

    /// Web downloads take slots first: a torrent starts only in a free one and gives it back,
    /// waiting in the queue again, when a web download needs it.
    @Test func aTorrentStartsOnlyInAFreeSlotAndGivesItBack() async throws {
        let first = try await seed(name: "one.bin", upload: 256 << 10)
        let second = try await seed(name: "two.bin", upload: 256 << 10)
        defer {
            // Best effort: temporary fixtures.
            try? FileManager.default.removeItem(at: first.root)
            try? FileManager.default.removeItem(at: second.root)
        }
        let store = try Store.inMemory()
        let one = try #require(try store.add(url: first.magnet).id)
        let two = try #require(try store.add(url: second.magnet).id)
        let slots = Mutex(1)
        let downloads = first.root.appending(path: "Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let engine = try TorrentEngine(store: store, directory: downloads, partials: first.root.appending(path: "Partial"),
                                       listen: "127.0.0.1:0", discovery: false, freeSlots: { slots.withLock { $0 } })
        await engine.start()
        let running = await engine.runningIDs
        #expect(running == [one], "one slot ran \(running)")
        #expect(try store.download(two)?.state == .queued)

        // A web download took the slot.
        slots.withLock { $0 = 0 }
        await engine.tick()
        #expect(await engine.runningIDs.isEmpty)
        #expect(try store.download(one)?.state == .queued, "the torrent did not go back to wait")

        slots.withLock { $0 = 2 }
        await engine.tick()
        #expect(Set(await engine.runningIDs) == [one, two])
        try await engine.halt([one, two]) { $0.state = .paused }
    }

    @Test func aFinishedTorrentGoesToTheChosenFolder() async throws {
        let seed = try await seed(upload: 1 << 20)
        defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
        let chosen = seed.root.appending(path: "Chosen")
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        let bookmark = Data("bookmark".utf8)
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: seed.magnet).id)
        let downloads = seed.root.appending(path: "Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let engine = try TorrentEngine(store: store, directory: downloads, partials: seed.root.appending(path: "Partial"),
                                       listen: "127.0.0.1:0", discovery: false, saveTarget: { .folder(chosen, bookmark: bookmark) })
        await engine.start()
        try await waitUntil(seconds: 60) { (try? store.download(id))?.state == .completed }
        let record = try #require(try store.download(id))
        #expect(record.folder == bookmark)
        #expect(!record.folderMissed)
        #expect(FileManager.default.fileExists(atPath: chosen.appending(path: "payload.bin").path))
        #expect(!FileManager.default.fileExists(atPath: downloads.appending(path: "payload.bin").path))
    }

    /// Settings promises every download shares the speed limit; libtorrent's own would leave a
    /// torrent at full speed beside a limited web download.
    @Test func aTorrentKeepsToItsSpeedLimit() async throws {
        let seed = try await seed()
        defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: seed.magnet).id)
        let downloads = seed.root.appending(path: "Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let engine = try TorrentEngine(store: store, directory: downloads, partials: seed.root.appending(path: "Partial"),
                                       listen: "127.0.0.1:0", discovery: false, speedLimit: { 1 << 20 })
        let began = ContinuousClock.now
        await engine.start()
        try await waitUntil(seconds: 60) { (try? store.download(id))?.state == .completed }
        // 4 MiB at 1 MiB a second; unlimited on loopback it finished inside one beat.
        let took = ContinuousClock.now - began
        #expect(took > .seconds(3), "4 MiB under a 1 MiB/s limit took \(took)")
    }

    /// A .torrent file brings its file list: added from the kept file, the row knows its size
    /// before any peer answers, which a bare magnet cannot; the magnet's peer hint then finds
    /// the seeder.
    @Test func aKeptTorrentFileGivesItsFileListWithoutPeers() async throws {
        let seed = try await seed(upload: 1 << 20)
        defer { try? FileManager.default.removeItem(at: seed.root) }  // best effort: a temporary fixture
        let store = try Store.inMemory()
        let engine = try engine(store, in: seed.root)
        let admitted = try TorrentFiles.admit(seed.root.appending(path: "seed.torrent"), into: engine.library)
        #expect(admitted.link.name == "payload.bin")

        // No peer hint: nothing can be fetched, yet the size is known from the file.
        let lone = try #require(try store.add(url: admitted.magnet).id)
        await engine.start()
        await engine.tick()
        #expect(try store.download(lone)?.totalBytes == Int64(seed.payload.count))
        #expect(try store.download(lone)?.receivedBytes == 0)
        try await engine.halt([lone]) { $0.state = .paused }

        let hinted = try #require(try store.add(url: admitted.magnet + "&x.pe=127.0.0.1:\(seed.seeder.listenPort)").id)
        await engine.start()
        try await waitUntil(seconds: 60) { (try? store.download(hinted))?.state == .completed }
        let file = engine.directory.appending(path: "payload.bin")
        #expect(SHA256.hash(data: try Data(contentsOf: file)) == SHA256.hash(data: seed.payload))
    }

    @Test func aTorrentFileIsCheckedBeforeItIsKept() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ferry-tf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }  // best effort: a temporary fixture
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = root.appending(path: "torrents")
        let corrupt = root.appending(path: "corrupt.torrent")
        try Data("d8:announce3:abce".utf8).write(to: corrupt)
        #expect(throws: TorrentError.self) { try TorrentFiles.admit(corrupt, into: library) }
        let huge = root.appending(path: "huge.torrent")
        try Data(count: TorrentFiles.maxBytes + 1).write(to: huge)
        #expect(throws: TorrentFiles.Refusal.tooLarge) { try TorrentFiles.admit(huge, into: library) }
        #expect((try? FileManager.default.contentsOfDirectory(atPath: library.path)) ?? [] == [], "a refused file was kept")
        let hints = TorrentFiles.peerHints(in: "magnet:?xt=urn:btih:00&x.pe=10.0.0.2:6881&x.pe=[::1]:51413&x.pe=bad")
        #expect(hints.map(\.ip) == ["10.0.0.2", "::1"])
        #expect(hints.map(\.port) == [6881, 51413])
    }

    @Test func aMagnetIsCheckedAndNamedWithoutASession() throws {
        let hash = "0123456789abcdef0123456789abcdef01234567"
        let link = try TorrentSession.parse(magnet: "magnet:?xt=urn:btih:\(hash)&dn=Field%20Notes.pdf")
        #expect(link.name == "Field Notes.pdf")
        #expect(link.infoHash == hash)
        #expect(try TorrentSession.parse(magnet: "magnet:?xt=urn:btih:\(hash)").name.isEmpty)
        #expect(throws: TorrentError.self) { try TorrentSession.parse(magnet: "magnet:?xt=urn:btih:nothex") }
        #expect(throws: TorrentError.self) { try TorrentSession.parse(magnet: "magnet:?dn=no-hash") }
    }

    /// A v2 magnet is known by its SHA-256 hash, and a hybrid by its v1 hash, the one v1 peers
    /// and the kept .torrent's name share (PLAN.md Phase 4: v1, v2 and hybrid).
    @Test func v2AndHybridMagnetsAreCheckedAndKnownByOneHash() throws {
        let v1 = "0123456789abcdef0123456789abcdef01234567"
        let v2 = "1f0e1d2c3b4a59687766554433221100ffeeddccbbaa99887766554433221100"
        let only2 = try TorrentSession.parse(magnet: "magnet:?xt=urn:btmh:1220\(v2)&dn=New.iso")
        #expect(only2.infoHash == v2)
        #expect(only2.name == "New.iso")
        let hybrid = try TorrentSession.parse(magnet: "magnet:?xt=urn:btih:\(v1)&xt=urn:btmh:1220\(v2)")
        #expect(hybrid.infoHash == v1)
        #expect(throws: TorrentError.self) { try TorrentSession.parse(magnet: "magnet:?xt=urn:btmh:1220abc") }
    }

    private func waitUntil(seconds: Double, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("timed out after \(seconds)s")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}
