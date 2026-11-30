import AVFoundation
import Foundation

/// Joins a media link's video and audio streams into one MP4 without ffmpeg (PLAN.md Phase 4b,
/// decision 0005): each DASH file's declared durations are zeroed first, then AVFoundation copies
/// both tracks into a passthrough export, so nothing is re-encoded.
public enum MediaJoin {
    public enum Failure: Error, CustomStringConvertible, Equatable {
        case noTrack(String)
        case export(String)
        public var description: String {
            switch self {
            case .noTrack(let what): "media(no \(what) track)"
            case .export(let why): "media(join failed: \(why))"
            }
        }
    }

    /// Writes `video` and `audio` joined to `destination`, replacing whatever is there.
    public static func join(video: URL, audio: URL, to destination: URL) async throws {
        _ = try DashFixup.zeroDeclaredDurations(of: video)
        _ = try DashFixup.zeroDeclaredDurations(of: audio)
        let videoAsset = AVURLAsset(url: video)
        let audioAsset = AVURLAsset(url: audio)
        guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first else { throw Failure.noTrack("video") }
        guard let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first else { throw Failure.noTrack("audio") }
        let videoRange = try await videoTrack.load(.timeRange)
        let audioRange = try await audioTrack.load(.timeRange)

        let composition = AVMutableComposition()
        let videoOut = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        let audioOut = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        try videoOut?.insertTimeRange(videoRange, of: videoTrack, at: .zero)
        try audioOut?.insertTimeRange(audioRange, of: audioTrack, at: .zero)
        videoOut?.preferredTransform = try await videoTrack.load(.preferredTransform)

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw Failure.export("no passthrough session")
        }
        try? FileManager.default.removeItem(at: destination)  // best effort: the export refuses to overwrite
        do {
            try await session.export(to: destination, as: .mp4)
        } catch {
            throw Failure.export(String(describing: error))
        }
    }

    /// One stream, video with sound or audio alone: its declared durations are zeroed in place.
    public static func single(_ file: URL) throws {
        _ = try DashFixup.zeroDeclaredDurations(of: file)
    }
}
