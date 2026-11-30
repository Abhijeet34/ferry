import AVFoundation
@testable import FerryKit
import Foundation
import Synchronization
import Testing

/// A media link through the web engine (PLAN.md Phase 4b): yt-dlp's part is stood in for by
/// `resolveMedia`, and the streams are the DASH fixtures served on loopback.
@Suite("Media download", .serialized)
struct MediaDownloadTests {
    private struct Streams {
        let video: RangeServer
        let audio: RangeServer
        let videoURL: URL
        let audioURL: URL
        func pair(title: String? = "Harbour Talk") -> MediaFound {
            MediaFound(title: title, streams: [MediaStream(url: videoURL, ext: "mp4", bytes: video.size), MediaStream(url: audioURL, ext: "m4a", bytes: audio.size)])
        }
    }

    private func serve(_ video: RangeServer.Options = .init(), _ audio: RangeServer.Options = .init()) async throws -> Streams {
        let v = try RangeServer(file: try #require(Bundle.module.url(forResource: "video.mp4", withExtension: nil, subdirectory: "dash")), options: video)
        let a = try RangeServer(file: try #require(Bundle.module.url(forResource: "audio.m4a", withExtension: nil, subdirectory: "dash")), options: audio)
        return Streams(video: v, audio: a, videoURL: try await v.start(), audioURL: try await a.start())
    }

    private func engine(_ store: Store, in dir: URL, resolve: @escaping @Sendable (String, String?) async throws -> MediaFound) -> DownloadEngine {
        let downloads = dir.appending(path: "Downloads")
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        var options = DownloadEngine.Options()
        options.connections = 2
        options.retryBaseDelay = .milliseconds(10)
        options.checkpointInterval = .milliseconds(20)
        options.retryDelays = [.seconds(3600)]
        options.resolveMedia = resolve
        return DownloadEngine(store: store, directory: downloads, partials: dir.appending(path: "Partials"), options: options)
    }

    private func waitFor(seconds: Double = 30, _ done: () throws -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if try done() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    @Test func theChosenFormatIsFetchedJoinedAndNamedFromThePage() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let streams = try await serve()
        defer { streams.video.stop(); streams.audio.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: "https://video.example/watch?v=1", fileName: "Harbour Talk.mp4", media: true).id)
        #expect(try store.download(id)?.kind == .media)
        let asked = Mutex<[String?]>([])
        let engine = engine(store, in: dir) { page, format in
            #expect(page == "https://video.example/watch?v=1")
            asked.withLock { $0.append(format) }
            return streams.pair()
        }
        try engine.chooseMedia(id, format: "137+140")
        await engine.start()
        await engine.idle()

        let record = try #require(try store.download(id))
        #expect(record.state == .completed, "\(record.lastError ?? "")")
        #expect(record.fileName == "Harbour Talk.mp4")
        #expect(asked.withLock { $0 } == ["137+140"])
        let file = engine.directory.appending(path: "Harbour Talk.mp4")
        let asset = AVURLAsset(url: file)
        #expect(abs(try await asset.load(.duration).seconds - 3.2) < 0.1)
        #expect(try await asset.loadTracks(withMediaType: .audio).count == 1)
        // Nothing of it stays in the private folder.
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.appending(path: "Partials").path).filter { $0.hasPrefix("\(id).") }
        #expect(left.isEmpty, "\(left)")
    }

    @Test func aRefusedStreamLinkIsAskedForAgainOnce() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var refusing = RangeServer.Options()
        refusing.statusAfterProbe = 403
        let expired = try await serve(refusing)
        let fresh = try await serve()
        defer { expired.video.stop(); expired.audio.stop(); fresh.video.stop(); fresh.audio.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: "https://video.example/watch?v=2", fileName: "Talk.mp4", media: true).id)
        let calls = Mutex(0)
        let engine = engine(store, in: dir) { _, _ in
            calls.withLock { $0 += 1; return $0 } == 1 ? expired.pair() : fresh.pair()
        }
        await engine.start()
        await engine.idle()

        let row = try store.download(id)
        #expect(row?.state == .completed, "\(row?.lastError ?? "")")
        #expect(calls.withLock { $0 } == 2)
    }

    @Test func aResumeAsksForFreshLinksAndSkipsAStreamAlreadyFetched() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // The audio's first answer waits 3 s, so the run is stopped with the video whole.
        var slow = RangeServer.Options()
        slow.firstAnswerDelay = 3
        let streams = try await serve(.init(), slow)
        defer { streams.video.stop(); streams.audio.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: "https://video.example/watch?v=3", fileName: "Talk.mp4", media: true).id)
        let calls = Mutex(0)
        let resolve: @Sendable (String, String?) async throws -> MediaFound = { _, _ in
            calls.withLock { $0 += 1 }
            return streams.pair()
        }
        let first = engine(store, in: dir, resolve: resolve)
        await first.start()
        // The video is whole once the run is on the audio's bytes.
        #expect(try await waitFor { FileManager.default.fileExists(atPath: first.mediaDoneFile(for: id).path) })
        await first.stop()
        let videoRequests = streams.video.seen.requests

        let second = engine(store, in: dir, resolve: resolve)
        await second.start()
        await second.idle()

        let row = try store.download(id)
        #expect(row?.state == .completed, "\(row?.lastError ?? "")")
        #expect(calls.withLock { $0 } == 2, "the resume did not ask for fresh links")
        #expect(streams.video.seen.requests == videoRequests, "the video was fetched again")
        let asset = AVURLAsset(url: second.directory.appending(path: "Talk.mp4"))
        #expect(abs(try await asset.load(.duration).seconds - 3.2) < 0.1)
    }

    /// Download again, as Paste a new link does, starts a media link over: no stream fetched for
    /// the old page is taken for the new one's.
    @Test func downloadAgainForgetsTheStreamsAlreadyFetched() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: "https://video.example/watch?v=4", fileName: "Talk.mp4", media: true).id)
        let engine = engine(store, in: dir) { _, _ in MediaFound(title: nil, streams: []) }
        try engine.chooseMedia(id, format: "18")
        let stream = engine.mediaStream(0, MediaStream(url: URL(string: "https://cdn.example/a")!, ext: "mp4", bytes: 1), for: id)
        try Data("old".utf8).write(to: stream)
        try Data("1".utf8).write(to: engine.mediaDoneFile(for: id))
        try store.update(id) { $0.state = .failed }

        try await engine.downloadAgain(id)

        for file in [stream, engine.mediaDoneFile(for: id), engine.mediaFormatFile(for: id)] {
            #expect(!FileManager.default.fileExists(atPath: file.path), "\(file.lastPathComponent) was kept")
        }
    }

    /// A page shared from another app has no name until its run: yt-dlp's title names it.
    @Test func aSharedPageIsNamedForItsTitle() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let streams = try await serve()
        defer { streams.video.stop(); streams.audio.stop() }
        let store = try Store.inMemory()
        let id = try #require(try store.add(url: "https://video.example/watch?v=5", media: true).id)
        let engine = engine(store, in: dir) { _, _ in streams.pair(title: "Talk: Part 1/2") }
        await engine.start()
        await engine.idle()

        let record = try #require(try store.download(id))
        #expect(record.state == .completed, "\(record.lastError ?? "")")
        #expect(record.fileName == "Talk - Part 1-2.mp4")
        #expect(FileManager.default.fileExists(atPath: engine.directory.appending(path: "Talk - Part 1-2.mp4").path))
    }

    @Test func onlyAWebPageCanBeAMediaLink() throws {
        let store = try Store.inMemory()
        #expect(throws: StoreError.self) { try store.add(url: "magnet:?xt=urn:btih:\(String(repeating: "a", count: 40))", media: true) }
        #expect(throws: StoreError.self) { try store.add(url: "file:///etc/passwd", media: true) }
    }
}
