import CryptoKit
import FerryKit
import Foundation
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

    private func engine(_ store: Store, in root: URL) throws -> TorrentEngine {
        let downloads = root.appending(path: "Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        return try TorrentEngine(store: store, directory: downloads, partials: root.appending(path: "Partial"),
                                 listen: "127.0.0.1:0", discovery: false)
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

    @Test func aMagnetIsCheckedAndNamedWithoutASession() throws {
        let hash = "0123456789abcdef0123456789abcdef01234567"
        let link = try TorrentSession.parse(magnet: "magnet:?xt=urn:btih:\(hash)&dn=Field%20Notes.pdf")
        #expect(link.name == "Field Notes.pdf")
        #expect(link.infoHash == hash)
        #expect(try TorrentSession.parse(magnet: "magnet:?xt=urn:btih:\(hash)").name.isEmpty)
        #expect(throws: TorrentError.self) { try TorrentSession.parse(magnet: "magnet:?xt=urn:btih:nothex") }
        #expect(throws: TorrentError.self) { try TorrentSession.parse(magnet: "magnet:?dn=no-hash") }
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
