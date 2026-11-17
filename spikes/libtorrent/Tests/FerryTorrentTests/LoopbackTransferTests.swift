import CryptoKit
import Foundation
import Testing
import FerryTorrent

@Suite struct LoopbackTransferTests {
    @Test func seederToDownloaderOverLoopbackIsByteIdentical() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ferry-lt-test-\(UUID().uuidString)")
        let seedDir = root.appending(path: "seed")
        let leechDir = root.appending(path: "leech")
        try FileManager.default.createDirectory(at: seedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: leechDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }  // best-effort cleanup of the fixture

        var bytes = [UInt8](repeating: 0, count: 20 * 1024 * 1024)
        var rng = SystemRandomNumberGenerator()
        for i in stride(from: 0, to: bytes.count, by: 8) {
            withUnsafeBytes(of: rng.next() as UInt64) { bytes.replaceSubrange(i..<i + 8, with: $0) }
        }
        let source = seedDir.appending(path: "payload.bin")
        try Data(bytes).write(to: source)
        let torrent = root.appending(path: "payload.torrent")
        try TorrentSession.createTorrent(file: source.path, output: torrent.path)

        let seeder = try TorrentSession(listen: "127.0.0.1:0", discovery: false)
        let leecher = try TorrentSession(listen: "127.0.0.1:0", discovery: false)
        let seedId = try seeder.addTorrentFile(torrent.path, savePath: seedDir.path)
        let leechId = try leecher.addTorrentFile(torrent.path, savePath: leechDir.path)
        #expect(seeder.listenPort > 0)

        try await waitUntil(seconds: 30) { seeder.status(seedId)?.isSeeding == true }
        try leecher.connectPeer(leechId, ip: "127.0.0.1", port: seeder.listenPort)
        try await waitUntil(seconds: 60) { leecher.status(leechId)?.isSeeding == true }

        #expect(leecher.pause(leechId))
        try await waitUntil(seconds: 10) { leecher.status(leechId)?.isPaused == true }
        let status = try #require(leecher.status(leechId))
        #expect(status.error.isEmpty)
        #expect(status.totalDone == Int64(bytes.count))

        let downloaded = try Data(contentsOf: leechDir.appending(path: "payload.bin"))
        #expect(SHA256.hash(data: downloaded) == SHA256.hash(data: Data(bytes)))
        #expect(seeder.remove(seedId, deleteFiles: false))
        #expect(leecher.remove(leechId, deleteFiles: false))
    }

    @Test func malformedMagnetIsReportedNotThrownAcrossC() throws {
        let session = try TorrentSession(listen: "127.0.0.1:0", discovery: false)
        #expect(throws: TorrentError.self) { try session.addMagnet("magnet:?xt=urn:btih:nothex", savePath: "/tmp") }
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
