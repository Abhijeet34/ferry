import AVFoundation

/// "Keep going when iOS would stop" (decision 0002, PLAN.md Phase 4): a looped silent buffer under
/// the `audio` background mode, so iOS keeps Ferry running while a torrent downloads or shares
/// after the owner leaves it. iOS closes peer sockets in a suspended app, and the continued task
/// covers only web downloads. Never acceptable on the App Store; Ferry is personal-use only, and the
/// owner chose it as an opt-in setting on 2026-11-17. Ported from the spike's `SilentAudio`.
@MainActor
final class KeepAlive {
    static let key = "keepAlive"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: key) }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var built = false
    private(set) var playing = false
    /// What the runner last asked for, so the end of an interruption restarts only a wanted one.
    private var wanted = false
    /// Set when starting failed, so the runner's once-a-second ask does not retry it every beat;
    /// cleared when it is no longer wanted or an interruption ends.
    private var failed = false
    /// From an interruption's start to its end: the runner's beat must not take the session back
    /// mid-call, as it did 1 s after one on the iPhone 13 (2026-11-30).
    private var interrupted = false
    private let note: (String) -> Void

    init(note: @escaping (String) -> Void) {
        self.note = note
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notification in
            let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let type = raw.flatMap(AVAudioSession.InterruptionType.init)
            MainActor.assumeIsolated { self?.interruption(type) }
        }
    }

    func set(_ want: Bool) {
        wanted = want
        if !want {
            failed = false
            // iOS does not promise an interruption's end; a fresh want starts clean.
            interrupted = false
        }
        if want, !playing, !failed, !interrupted {
            start()
        } else if !want, playing {
            stop()
            note("keepalive-stop")
        }
    }

    private func start() {
        do {
            let session = AVAudioSession.sharedInstance()
            // mixWithOthers, so the owner's own music and calls go on untouched.
            try session.setCategory(.playback, options: [.mixWithOthers])
            try session.setActive(true)
            let format = engine.mainMixerNode.outputFormat(forBus: 0)
            if !built {
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: format)
                built = true
            }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate)) else {
                throw CocoaError(.featureUnsupported)
            }
            buffer.frameLength = buffer.frameCapacity
            // A PCM buffer's memory is not guaranteed to be zeroed, and anything else is heard.
            if let channels = buffer.floatChannelData {
                for channel in 0..<Int(format.channelCount) {
                    channels[channel].update(repeating: 0, count: Int(buffer.frameLength))
                }
            }
            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            player.play()
            playing = true
            note("keepalive-start")
        } catch {
            failed = true
            stop()
            note("keepalive-failed \(error)")
        }
    }

    private func stop() {
        player.stop()
        engine.stop()
        playing = false
        // Best effort: deactivating fails harmlessly when another app has taken the session.
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// A call takes the session and stops the engine; when it ends, the silence starts again if
    /// it is still wanted. Meanwhile iOS may suspend Ferry, and torrents carry on on return.
    private func interruption(_ type: AVAudioSession.InterruptionType?) {
        switch type {
        case .began:
            guard playing else { return }
            interrupted = true
            stop()
            note("keepalive-interrupted")
        case .ended:
            interrupted = false
            failed = false
            if wanted, !playing { start() }
        default:
            break
        }
    }
}
