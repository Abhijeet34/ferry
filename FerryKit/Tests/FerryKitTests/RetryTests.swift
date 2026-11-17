import Foundation
import Testing
@testable import FerryKit

@Suite("Retry, back-off and User-Agent", .serialized)
struct RetryTests {
    private static let mib = 1 << 20

    private func serve(size: Int, _ options: RangeServer.Options) async throws -> (RangeServer, URL, URL, String) {
        let dir = try Fixtures.tempDirectory()
        let source = try Fixtures.randomFile(size: size, in: dir)
        let server = try RangeServer(file: source, options: options)
        let url = try await server.start()
        return (server, url, dir, try Fixtures.sha256(source))
    }

    @Test(arguments: [403, 429, 503])
    func aServerCappingConnectionsIsBackedOffNotFailed(status: Int) async throws {
        var options = RangeServer.Options()
        options.maxConcurrent = 2
        options.overLimitStatus = status
        options.bytesPerSecond = 16 * Self.mib
        let (server, url, dir, expected) = try await serve(size: 16 * Self.mib + 1, options)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.bin")

        let stats = try await SegmentedDownload(
            url: url, destination: output, connections: 8, minSplit: Int64(Self.mib), retryBaseDelay: .milliseconds(10)
        ).run()
        #expect(try Fixtures.sha256(output) == expected)
        #expect(server.seen.rejected > 0)
        #expect(stats.retries > 0)
        #expect(stats.connectionLimit <= 2)
    }

    @Test func droppedConnectionsResumeWhereTheyStopped() async throws {
        var options = RangeServer.Options()
        options.dropAfterBytes = 3 * Self.mib / 2
        options.drops = 3
        let (server, url, dir, expected) = try await serve(size: 16 * Self.mib + 3, options)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.bin")

        let stats = try await SegmentedDownload(
            url: url, destination: output, connections: 4, minSplit: Int64(Self.mib), retryBaseDelay: .milliseconds(10)
        ).run()
        #expect(try Fixtures.sha256(output) == expected)
        #expect(stats.retries == 3)
        // Each retried range restarts at its own cursor, so nothing is fetched twice.
        #expect(stats.bytes == Int64(16 * Self.mib + 3))
    }

    @Test func retryAfterIsHonoured() async throws {
        var options = RangeServer.Options()
        options.maxConcurrent = 1
        options.overLimitStatus = 429
        options.retryAfter = "1"
        options.bytesPerSecond = 32 * Self.mib
        let (server, url, dir, expected) = try await serve(size: 8 * Self.mib, options)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.bin")

        let stats = try await SegmentedDownload(
            url: url, destination: output, connections: 2, minSplit: Int64(Self.mib), retryBaseDelay: .milliseconds(1)
        ).run()
        #expect(try Fixtures.sha256(output) == expected)
        // With a 1 ms base delay only Retry-After can account for a wait of a second.
        #expect(stats.seconds >= 1)
    }

    @Test func aMissingFileFailsAtOnceWithoutRetrying() async throws {
        var options = RangeServer.Options()
        options.statusAfterProbe = 404
        let (server, url, dir, _) = try await serve(size: 8 * Self.mib, options)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }

        let download = SegmentedDownload(
            url: url, destination: dir.appendingPathComponent("out.bin"), connections: 4,
            minSplit: Int64(Self.mib), retryBaseDelay: .milliseconds(10)
        )
        await #expect(throws: DownloadError.httpStatus(404)) { try await download.run() }
        // The probe plus one request per range: nothing was retried.
        #expect(server.seen.requests <= 5)
    }

    @Test func aServerThatNeverRecoversFailsAfterTheRetryLimit() async throws {
        var options = RangeServer.Options()
        options.statusAfterProbe = 503
        let (server, url, dir, _) = try await serve(size: 2 * Self.mib, options)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }

        let download = SegmentedDownload(
            url: url, destination: dir.appendingPathComponent("out.bin"), connections: 1,
            maxRetries: 3, retryBaseDelay: .milliseconds(5)
        )
        await #expect(throws: DownloadError.httpStatus(503)) { try await download.run() }
        // The probe, the first attempt and three retries.
        #expect(server.seen.requests == 5)
    }

    @Test func theUserAgentReachesTheProbeAndEveryRange() async throws {
        let (server, url, dir, _) = try await serve(size: 8 * Self.mib, RangeServer.Options())
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        _ = try await SegmentedDownload(
            url: url, destination: dir.appendingPathComponent("out.bin"), connections: 4,
            minSplit: Int64(Self.mib), userAgent: SegmentedDownload.browserUserAgent
        ).run()
        #expect(server.seen.userAgents == [SegmentedDownload.browserUserAgent])
        #expect(server.seen.requests >= 5)
    }
}
