import AVFoundation
@testable import FerryKit
import Foundation
import Testing

/// Joining a media link's streams (PLAN.md Phase 4b) on fixtures shaped like YouTube's DASH files:
/// fragmented MP4 whose moov declares the full duration, which AVFoundation reads twice over.
@Suite("Media join")
struct MediaJoinTests {
    /// A private copy of a fixture, since the fixup patches in place.
    private func fixture(_ name: String, in dir: URL) throws -> URL {
        let source = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "dash"))
        let copy = dir.appending(path: name)
        try FileManager.default.copyItem(at: source, to: copy)
        return copy
    }

    private func seconds(_ url: URL) async throws -> Double {
        try await AVURLAsset(url: url).load(.duration).seconds
    }

    @Test func theFixtureReadsTwiceItsLengthUntilItsDurationsAreZeroed() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = try fixture("video.mp4", in: dir)
        #expect(abs(try await seconds(video) - 6.4) < 0.05, "the fixture no longer shows the doubling it stands for")
        let patches = try DashFixup.zeroDeclaredDurations(of: video)
        #expect(patches.map(\.box).sorted() == ["mdhd", "mvhd", "tkhd"])
        #expect(abs(try await seconds(video) - 3.2) < 0.05)
    }

    @Test func videoAndAudioJoinIntoOneFileOfTheRightLength() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let joined = dir.appending(path: "joined.mp4")
        try await MediaJoin.join(video: try fixture("video.mp4", in: dir), audio: try fixture("audio.m4a", in: dir), to: joined)

        let asset = AVURLAsset(url: joined)
        #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
        #expect(try await asset.loadTracks(withMediaType: .audio).count == 1)
        // The longer stream's length, not the 6.4 s the declared durations add.
        #expect(abs(try await seconds(joined) - 3.2) < 0.1)
        #expect(try await asset.load(.isPlayable))
    }

    @Test func aFileWithoutVideoIsRefusedNotJoined() async throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = try fixture("audio.m4a", in: dir)
        await #expect(throws: MediaJoin.Failure.noTrack("video")) {
            try await MediaJoin.join(video: audio, audio: audio, to: dir.appending(path: "x.mp4"))
        }
    }
}
