import AVFoundation

/// Mode `audio`: plays a looping silent buffer under the `audio` background mode, which keeps
/// the process running after the user leaves the app. Never acceptable on the App Store; Ferry
/// is personal-use only, and the owner chose it as an opt-in setting on 2026-11-17.
@MainActor
final class SilentAudio {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()

    func start() throws {
        let session = AVAudioSession.sharedInstance()
        // mixWithOthers so the user's own music is not interrupted.
        try session.setCategory(.playback, options: [.mixWithOthers])
        try session.setActive(true)
        let format = engine.mainMixerNode.outputFormat(forBus: 0)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate)) else {
            throw CocoaError(.featureUnsupported)
        }
        buffer.frameLength = buffer.frameCapacity
        // PCM buffer memory is not guaranteed to be zeroed.
        if let channels = buffer.floatChannelData {
            for channel in 0..<Int(format.channelCount) {
                channels[channel].update(repeating: 0, count: Int(buffer.frameLength))
            }
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try engine.start()
        player.scheduleBuffer(buffer, at: nil, options: .loops)
        player.play()
    }

    func stop() {
        player.stop()
        engine.stop()
        // Best-effort: deactivation fails harmlessly if another app took the session.
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
