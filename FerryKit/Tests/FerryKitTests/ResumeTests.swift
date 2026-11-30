import Foundation
import Synchronization
import Testing
@testable import FerryKit

@Suite("Resume after pause, kill and file change", .serialized)
struct ResumeTests {
    private static let mib = 1 << 20

    private func serve(size: Int, _ options: RangeServer.Options) async throws -> (RangeServer, URL, URL, String) {
        let dir = try Fixtures.tempDirectory()
        let source = try Fixtures.randomFile(size: size, in: dir)
        let server = try RangeServer(file: source, options: options)
        let url = try await server.start()
        return (server, url, dir, try Fixtures.sha256(source))
    }

    private var throttled: RangeServer.Options {
        var options = RangeServer.Options()
        options.bytesPerSecond = 2 * Self.mib
        return options
    }

    /// Runs a download until at least `bytes` are checkpointed, then cancels it, as a pause does.
    private func pause(_ url: URL, to output: URL, after bytes: Int64) async throws -> Checkpoint {
        let latest = Mutex<Checkpoint?>(nil)
        let download = SegmentedDownload(
            url: url, destination: output, connections: 4, minSplit: Int64(Self.mib),
            checkpointInterval: .milliseconds(20),
            checkpoint: { checkpoint in
                latest.withLock { $0 = checkpoint }
            }
        )
        let run = Task { try await download.run() }
        while (latest.withLock { $0?.receivedBytes ?? 0 }) < bytes {
            try await Task.sleep(for: .milliseconds(20))
        }
        download.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        return try #require(latest.withLock { $0 })
    }

    /// Pause tapped while a resumed download is still asking the server: its saved ranges must
    /// survive, or the next run starts again from zero.
    @Test func stoppingAResumeBeforeItStartsKeepsTheSavedRanges() async throws {
        let (server, url, dir, _) = try await serve(size: 24 * Self.mib + 5, throttled)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.bin")
        let saved = try await pause(url, to: output, after: Int64(4 * Self.mib))
        let reported = Mutex<[Checkpoint]>([])
        let download = SegmentedDownload(url: url, destination: output, resume: saved, checkpoint: { checkpoint in
            reported.withLock { $0.append(checkpoint) }
        })
        download.cancel()
        await #expect(throws: CancellationError.self) { try await download.run() }
        #expect(reported.withLock { $0 }.allSatisfy { !$0.ranges.isEmpty }, "an empty checkpoint would erase the saved progress")
    }

    @Test func pauseThenResumeFetchesOnlyTheRest() async throws {
        let (server, url, dir, expected) = try await serve(size: 24 * Self.mib + 5, throttled)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.bin")
        let saved = try await pause(url, to: output, after: Int64(4 * Self.mib))

        let stats = try await SegmentedDownload(url: url, destination: output, resume: saved).run()
        #expect(stats.resumedBytes == saved.receivedBytes)
        #expect(stats.bytes == Int64(24 * Self.mib + 5))
        #expect(try Fixtures.sha256(output) == expected)
    }

    @Test func aChangedETagBetweenRunsRestartsFromZero() async throws {
        let (server, url, dir, expected) = try await serve(size: 24 * Self.mib, throttled)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.bin")
        let saved = try await pause(url, to: output, after: Int64(4 * Self.mib))

        server.options.etag = "\"v2\""
        server.options.bytesPerSecond = nil
        let stats = try await SegmentedDownload(url: url, destination: output, resume: saved).run()
        #expect(stats.resumedBytes == 0)
        #expect(try Fixtures.sha256(output) == expected)
    }

    @Test func aMissingPartialFileRestartsFromZero() async throws {
        let (server, url, dir, expected) = try await serve(size: 24 * Self.mib, throttled)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.bin")
        let saved = try await pause(url, to: output, after: Int64(4 * Self.mib))

        try FileManager.default.removeItem(at: output)
        server.options.bytesPerSecond = nil
        let stats = try await SegmentedDownload(url: url, destination: output, resume: saved).run()
        #expect(stats.resumedBytes == 0)
        #expect(try Fixtures.sha256(output) == expected)
    }

    @Test func aKilledProcessResumesFromTheSharedStore() async throws {
        let (server, url, dir, expected) = try await serve(size: 32 * Self.mib + 9, throttled)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let databaseURL = dir.appendingPathComponent("ferry.sqlite")
        let output = dir.appendingPathComponent("out.bin")
        let store = try Store.shared(at: databaseURL)
        let id = try #require(try store.add(url: url.absoluteString).id)

        let helper = Process()
        helper.executableURL = try Self.helperURL()
        helper.arguments = [databaseURL.path, String(id), output.path]
        try helper.run()
        let deadline = ContinuousClock.now + .seconds(30)
        while (try store.checkpoint(for: id)?.receivedBytes ?? 0) < Int64(4 * Self.mib) {
            #expect(helper.isRunning, "ferry-fetch exited before it was killed")
            guard helper.isRunning, ContinuousClock.now < deadline else { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        // SIGKILL: no handler runs, so only what reached the store and the disk survives.
        kill(helper.processIdentifier, SIGKILL)
        helper.waitUntilExit()
        #expect(helper.terminationReason == .uncaughtSignal)

        let saved = try #require(try store.checkpoint(for: id))
        #expect(saved.receivedBytes < Int64(32 * Self.mib + 9))
        server.options.bytesPerSecond = nil
        let stats = try await SegmentedDownload(url: url, destination: output, resume: saved).run()
        #expect(stats.resumedBytes == saved.receivedBytes)
        #expect(try Fixtures.sha256(output) == expected)
    }

    /// `ferry-fetch` is built next to the test bundle, because the test target depends on it.
    private static func helperURL() throws -> URL {
        let url = Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ferry-fetch")
        try #require(FileManager.default.isExecutableFile(atPath: url.path), "no ferry-fetch at \(url.path)")
        return url
    }
}

/// Only here so `Bundle(for:)` can find the test bundle, whose directory holds `ferry-fetch`.
private final class BundleMarker {}
