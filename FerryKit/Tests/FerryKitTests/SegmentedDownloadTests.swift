import Foundation
import Testing
@testable import FerryKit

@Suite("Segmented HTTP download", .serialized)
struct SegmentedDownloadTests {
    private static let mib = 1 << 20

    private func serve(size: Int, _ options: RangeServer.Options = .init()) async throws -> (RangeServer, URL, URL, String) {
        let dir = try Fixtures.tempDirectory()
        let source = try Fixtures.randomFile(size: size, in: dir)
        let server = try RangeServer(file: source, options: options)
        let url = try await server.start()
        return (server, url, dir, try Fixtures.sha256(source))
    }

    @Test func probeReportsLengthRangesAndValidator() async throws {
        let (server, url, dir, _) = try await serve(size: 3 * Self.mib + 7)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let result = try await Probe.run(url, session: URLSession(configuration: .ephemeral))
        #expect(result == ProbeResult(length: Int64(3 * Self.mib + 7), acceptsRanges: true, validator: "\"v1\"", fileName: "file.bin", isWebPage: false))
    }

    @Test func probeDetectsServerWithoutRanges() async throws {
        var options = RangeServer.Options()
        options.supportsRanges = false
        let (server, url, dir, _) = try await serve(size: Self.mib, options)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let result = try await Probe.run(url, session: URLSession(configuration: .ephemeral))
        #expect(result.acceptsRanges == false)
        #expect(result.length == Int64(Self.mib))
    }

    @Test(arguments: [1, 4, 8, 16])
    func segmentedDownloadIsByteIdentical(connections: Int) async throws {
        // An odd size so the last segment and the clipping path are both exercised.
        let (server, url, dir, expected) = try await serve(size: 64 * Self.mib + 12_345)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out-\(connections).bin")
        let stats = try await SegmentedDownload(url: url, destination: output, connections: connections).run()
        #expect(stats.bytes == Int64(64 * Self.mib + 12_345))
        #expect(try Fixtures.sha256(output) == expected)
    }

    /// A sharing link answers with a page for people (a viewer, a sign-in) under a name that
    /// looks like a file; the type says it is a page, unless the server asks for it to be saved.
    @Test(arguments: [
        ("text/html; charset=utf-8", nil, true),
        ("application/xhtml+xml", nil, true),
        ("text/html", "attachment; filename=\"report.html\"", false),
        ("application/octet-stream", nil, false),
    ] as [(String, String?, Bool)])
    func probeTellsAWebPageFromAFile(type: String, disposition: String?, isPage: Bool) async throws {
        var options = RangeServer.Options()
        options.contentType = type
        options.contentDisposition = disposition
        let (server, url, dir, _) = try await serve(size: 1024, options)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let result = try await Probe.run(url, session: URLSession(configuration: .ephemeral))
        #expect(result.isWebPage == isPage)
    }

    @Test func probeNamesTheFileFromContentDispositionSanitized() async throws {
        var options = RangeServer.Options()
        options.contentDisposition = #"attachment; filename="../../escape.bin"; filename*=UTF-8''..%2F%2E%2E%2Fr%C3%A9sum%C3%A9.pdf"#
        let (server, url, dir, _) = try await serve(size: 1024, options)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let result = try await Probe.run(url, session: URLSession(configuration: .ephemeral))
        #expect(result.fileName == "résumé.pdf")
    }

    @Test func serverWithoutRangesOrLengthStreamsToTheEnd() async throws {
        var options = RangeServer.Options()
        options.supportsRanges = false
        options.sendsLength = false
        let (server, url, dir, expected) = try await serve(size: 5 * Self.mib + 3, options)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.bin")
        let stats = try await SegmentedDownload(url: url, destination: output, connections: 8).run()
        #expect(stats.bytes == Int64(5 * Self.mib + 3))
        #expect(try Fixtures.sha256(output) == expected)
    }

    @Test func aMatchingChecksumPassesInEitherCase() async throws {
        let (server, url, dir, expected) = try await serve(size: 6 * Self.mib + 1)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.bin")
        _ = try await SegmentedDownload(url: url, destination: output, sha256: expected.uppercased()).run()
        #expect(try Fixtures.sha256(output) == expected)
    }

    @Test func aWrongChecksumFailsTheDownloadNamingBothHashes() async throws {
        let (server, url, dir, expected) = try await serve(size: 6 * Self.mib + 1)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let wrong = String(repeating: "0", count: 64)
        let download = SegmentedDownload(url: url, destination: dir.appendingPathComponent("out.bin"), sha256: wrong)
        await #expect(throws: DownloadError.checksumMismatch(expected: wrong, actual: expected)) { try await download.run() }
    }

    @Test func serverWithoutRangesFallsBackToOneConnection() async throws {
        var options = RangeServer.Options()
        options.supportsRanges = false
        let (server, url, dir, expected) = try await serve(size: 9 * Self.mib + 1, options)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.bin")
        _ = try await SegmentedDownload(url: url, destination: output, connections: 8).run()
        #expect(try Fixtures.sha256(output) == expected)
    }

    @Test func idleConnectionsStealTheSlowSegmentsTail() async throws {
        var options = RangeServer.Options()
        options.bytesPerSecond = 8 * Self.mib
        options.slowFirstSegmentDivisor = 8
        let (server, url, dir, expected) = try await serve(size: 32 * Self.mib, options)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.bin")
        let stats = try await SegmentedDownload(url: url, destination: output, connections: 4, minSplit: Int64(Self.mib)).run()
        #expect(stats.steals >= 1)
        #expect(try Fixtures.sha256(output) == expected)
        // Without stealing the slow 8 MiB segment alone takes 8 s at 1 MiB/s.
        #expect(stats.seconds < 6)
    }

    @Test func parallelConnectionsBeatOneOnAThrottledServer() async throws {
        var options = RangeServer.Options()
        options.bytesPerSecond = 4 * Self.mib
        let (server, url, dir, _) = try await serve(size: 24 * Self.mib, options)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let one = try await SegmentedDownload(url: url, destination: dir.appendingPathComponent("a.bin"), connections: 1).run()
        let eight = try await SegmentedDownload(url: url, destination: dir.appendingPathComponent("b.bin"), connections: 8, minSplit: Int64(Self.mib)).run()
        // 24 MiB at 4 MiB/s per connection: about 6 s on one, under 1.5 s on eight with overhead.
        #expect(one.seconds / eight.seconds > 4, "one: \(one.seconds)s, eight: \(eight.seconds)s")
    }

    @Test func fileChangedSinceProbeIsRefusedNotSpliced() async throws {
        var options = RangeServer.Options()
        // Simulates the file being replaced between the probe and the segment requests.
        options.etagAfterFirstRequest = "\"v2\""
        let (server, url, dir, _) = try await serve(size: 16 * Self.mib, options)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let download = SegmentedDownload(url: url, destination: dir.appendingPathComponent("out.bin"), connections: 4)
        await #expect(throws: DownloadError.validatorChanged) {
            _ = try await download.run()
        }
    }

    /// RFC 9110 section 13.1.5: a weak ETag may not go in If-Range, and a strict server ignores
    /// Range when it does; the download must still run in parallel and come out whole.
    @Test func aWeakETagStillDownloadsInParallel() async throws {
        var options = RangeServer.Options()
        options.etag = "W/\"v1\""
        let (server, url, dir, expected) = try await serve(size: 16 * Self.mib + 3, options)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.bin")
        let stats = try await SegmentedDownload(url: url, destination: output, connections: 4).run()
        #expect(try Fixtures.sha256(output) == expected)
        #expect(stats.connectionLimit == 4)
    }

    @Test func aWeakETagThatChangesIsRefusedNotSpliced() async throws {
        var options = RangeServer.Options()
        options.etag = "W/\"v1\""
        options.etagAfterFirstRequest = "W/\"v2\""
        let (server, url, dir, _) = try await serve(size: 16 * Self.mib, options)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let download = SegmentedDownload(url: url, destination: dir.appendingPathComponent("out.bin"), connections: 4)
        await #expect(throws: DownloadError.validatorChanged) {
            _ = try await download.run()
        }
    }

    /// RFC 9110 section 14.4: a server may send less of a range than asked. That is not a fault,
    /// so the rest is asked for at once and the connection count holds.
    @Test func aServerThatCapsEachRangeKeepsEveryConnection() async throws {
        var options = RangeServer.Options()
        options.partialCap = Int64(Self.mib)
        let (server, url, dir, expected) = try await serve(size: 12 * Self.mib + 5, options)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.bin")
        let stats = try await SegmentedDownload(url: url, destination: output, connections: 4).run()
        #expect(try Fixtures.sha256(output) == expected)
        #expect(stats.connectionLimit == 4, "capped replies halved the connections to \(stats.connectionLimit)")
        #expect(stats.retries == 0)
    }

    /// One reset halves the connections; a calm spell after it earns them back.
    @Test func connectionsGrowBackAfterACalmSpell() async throws {
        var options = RangeServer.Options()
        options.bytesPerSecond = 4 * Self.mib
        options.dropAfterBytes = Self.mib / 2
        options.drops = 1
        let (server, url, dir, expected) = try await serve(size: 24 * Self.mib, options)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.bin")
        let stats = try await SegmentedDownload(
            url: url, destination: output, connections: 4, minSplit: Int64(Self.mib),
            retryBaseDelay: .milliseconds(10), regrowAfter: .milliseconds(300)
        ).run()
        #expect(try Fixtures.sha256(output) == expected)
        #expect(stats.retries >= 1, "the reset never happened")
        #expect(stats.connectionLimit == 4, "the limit stayed at \(stats.connectionLimit) after the calm spell")
    }

    @Test func progressIsMonotonicAndEndsAtTheFileSize() async throws {
        let (server, url, dir, _) = try await serve(size: 10 * Self.mib + 3)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let seen = Samples()
        _ = try await SegmentedDownload(url: url, destination: dir.appendingPathComponent("out.bin"), connections: 4) {
            seen.append($0)
        }.run()
        let values = seen.values
        #expect(values == values.sorted())
        #expect(values.last == Int64(10 * Self.mib + 3))
    }

    @Test func cancelStopsTheDownloadWithCancellationError() async throws {
        var options = RangeServer.Options()
        options.bytesPerSecond = Self.mib
        let (server, url, dir, _) = try await serve(size: 32 * Self.mib, options)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let download = SegmentedDownload(url: url, destination: dir.appendingPathComponent("out.bin"), connections: 2)
        let clock = ContinuousClock()
        let started = clock.now
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            download.cancel()
        }
        await #expect(throws: CancellationError.self) {
            _ = try await download.run()
        }
        // At 1 MiB/s per connection the full file would take 16 s.
        #expect(clock.now - started < .seconds(5))
    }

    @Test func cancelBeforeRunIsNotLost() async throws {
        let (server, url, dir, _) = try await serve(size: 8 * Self.mib)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let download = SegmentedDownload(url: url, destination: dir.appendingPathComponent("out.bin"), connections: 2)
        download.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await download.run()
        }
    }

    /// Opt-in: `FERRY_BENCH=1 swift test --filter benchmark` writes 1 GiB at full loopback speed.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FERRY_BENCH"] == "1"))
    func benchmarkOneGiBEightConnections() async throws {
        let (server, url, dir, expected) = try await serve(size: 1024 * Self.mib)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.bin")
        let stats = try await SegmentedDownload(url: url, destination: output, connections: 8).run()
        #expect(try Fixtures.sha256(output) == expected)
        let rate = Double(stats.bytes) / Double(Self.mib) / stats.seconds
        print("BENCH 1 GiB, 8 connections: \(String(format: "%.2f", stats.seconds)) s, \(String(format: "%.0f", rate)) MiB/s, steals \(stats.steals)")
    }
}

/// Collects progress callbacks, which arrive on the engine's delegate queue.
private final class Samples: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Int64] = []

    func append(_ value: Int64) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }

    var values: [Int64] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
