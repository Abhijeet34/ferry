import BackgroundTasks
import FerryKit
import Foundation
import Observation
import UIKit

enum Mode: String, CaseIterable, Identifiable, Sendable {
    case plain, bgsession, continued, audio
    var id: String { rawValue }
}

/// Runs one mode for a fixed wall-clock window and samples bytes once a second while the
/// process is alive. Gaps in the samples are time the system suspended the app.
///
/// Launch arguments drive unattended runs: `-mode <name> -url <url> -seconds <n>`.
@MainActor
@Observable
final class Runner {
    private(set) var mode: Mode?
    private(set) var bytes: Int64 = 0
    private(set) var status = "idle"
    private(set) var logPath = ""

    let url: URL
    let seconds: Double
    let connections: Int

    @ObservationIgnored private let counter = ByteCounter()
    @ObservationIgnored private var log: RunLog?
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var download: SegmentedDownload?
    @ObservationIgnored private var driver: BackgroundSessionDriver?
    @ObservationIgnored private var continuedTask: BGContinuedProcessingTask?
    @ObservationIgnored private var audio: SilentAudio?
    @ObservationIgnored private var appState = "active"
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private static let defaults = UserDefaults.standard

    init() {
        url = URL(string: Self.defaults.string(forKey: "url") ?? "") ?? URL(string: "https://nbg1-speed.hetzner.com/10GB.bin")!
        let configured = Self.defaults.double(forKey: "seconds")
        seconds = configured > 0 ? configured : 600
        let requested = Self.defaults.integer(forKey: "connections")
        connections = requested > 0 ? requested : 8
        observe()
        // An explicit -mode is a new run and wins over a marker a killed run left behind;
        // without it, a stale marker silently swallowed the requested run.
        if let requested = Self.defaults.string(forKey: "mode").flatMap(Mode.init(rawValue:)) {
            for key in ["activeMode", "activeStart", "activeLog"] { Self.defaults.removeObject(forKey: key) }
            start(requested)
        } else if let resumed = Self.defaults.string(forKey: "activeMode").flatMap(Mode.init(rawValue:)) {
            resume(resumed)
        }
    }

    func start(_ mode: Mode) {
        guard self.mode == nil else { return }
        do {
            let log = try RunLog(mode: mode.rawValue)
            self.log = log
            logPath = log.url.lastPathComponent
            Self.defaults.set(mode.rawValue, forKey: "activeMode")
            Self.defaults.set(log.startDate, forKey: "activeStart")
            Self.defaults.set(log.url.lastPathComponent, forKey: "activeLog")
        } catch {
            status = "log failed: \(error)"
            return
        }
        self.mode = mode
        stopRequested = false
        counter.store(0)
        let free = (try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? -1
        note("start mode=\(mode.rawValue) url=\(url.absoluteString) seconds=\(Int(seconds)) connections=\(connections) freeBytes=\(free) device=\(UIDevice.current.model) os=\(UIDevice.current.systemVersion)")
        status = "running \(mode.rawValue)"

        switch mode {
        case .plain:
            Task { await foregroundLoop() }
        case .audio:
            let audio = SilentAudio()
            do {
                try audio.start()
                self.audio = audio
                note("audio-started")
            } catch {
                note("audio-failed \(error)")
            }
            Task { await foregroundLoop() }
        case .continued:
            submitContinuedTask()
            Task { await foregroundLoop() }
        case .bgsession:
            Task { await startBackgroundSession() }
        }
        Task { await sample() }
    }

    /// The process was relaunched mid-run (the system killed it, or woke it for session events).
    private func resume(_ mode: Mode) {
        let start = Self.defaults.object(forKey: "activeStart") as? Date ?? Date()
        let existing = Self.defaults.string(forKey: "activeLog").map { URL.documentsDirectory.appending(path: $0) }
        guard let log = try? RunLog(mode: mode.rawValue, startDate: start, existing: existing) else { return }
        self.log = log
        self.mode = mode
        logPath = log.url.lastPathComponent
        note("relaunched; in-process downloads from the previous process are gone")
        status = "resumed \(mode.rawValue)"
        if mode == .bgsession {
            // Recreating the session with the same identifier reattaches to nsurlsessiond's tasks.
            driver = makeDriver(length: 0)
            driver?.refresh()
        }
        Task { await sample() }
    }

    func stop() {
        guard let mode, let log else { return }
        if let driver, !stopRequested {
            // Collect what nsurlsessiond moved while this process was suspended before cancelling it.
            stopRequested = true
            driver.refresh { [weak self] in
                Task { @MainActor in self?.finishStop(mode: mode, log: log) }
            }
            return
        }
        finishStop(mode: mode, log: log)
    }

    private func finishStop(mode: Mode, log: RunLog) {
        stopRequested = true
        download?.cancel()
        driver?.cancel()
        continuedTask?.setTaskCompleted(success: true)
        continuedTask = nil
        audio?.stop()
        audio = nil
        let total = counter.load()
        let rate = Double(total) / max(log.elapsed, 1) / 1_048_576
        note("end mode=\(mode.rawValue) bytes=\(total) avgMiBps=\(String(format: "%.2f", rate))")
        status = "done \(mode.rawValue): \(String(format: "%.2f", rate)) MiB/s average"
        Self.defaults.removeObject(forKey: "activeMode")
        Self.defaults.removeObject(forKey: "activeStart")
        Self.defaults.removeObject(forKey: "activeLog")
        self.mode = nil
    }

    private func note(_ text: String) {
        log?.row(bytes: counter.load(), state: appState, note: text)
    }

    private func sample() async {
        while let log, mode != nil {
            bytes = counter.load()
            log.row(bytes: bytes, state: appState)
            if let task = continuedTask {
                task.progress.completedUnitCount = min(bytes / 1_048_576, task.progress.totalUnitCount - 1)
            }
            if log.elapsed >= seconds {
                stop()
                return
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// Modes plain, continued and audio: Ferry's own engine, restarted on error the way the
    /// product will, so a connection the system cut during suspension shows as an error row.
    private func foregroundLoop() async {
        var base: Int64 = 0
        let destination = URL.cachesDirectory.appending(path: "payload.bin")
        while !stopRequested {
            let offset = base
            let counter = counter
            let download = SegmentedDownload(url: url, destination: destination, connections: connections) { received in
                counter.store(offset + received)
            }
            self.download = download
            do {
                let stats = try await download.run()
                base += stats.bytes
                note("loop-complete")
            } catch is CancellationError {
                break
            } catch {
                base = counter.load()
                note("error \(error)")
                try? await Task.sleep(for: .seconds(2))
            }
            // Measured, never kept.
            try? FileManager.default.removeItem(at: destination)
        }
        // The cancel path breaks out above before the in-loop removal; without this a
        // preallocated payload of up to the file's full size stays on the phone.
        try? FileManager.default.removeItem(at: destination)
    }

    private func startBackgroundSession() async {
        do {
            let probe = try await Probe.run(url, session: .shared)
            note("probe length=\(probe.length ?? -1) ranges=\(probe.acceptsRanges)")
            guard let length = probe.length, probe.acceptsRanges else {
                note("bgsession needs a ranged URL")
                return stop()
            }
            driver = makeDriver(length: length)
            driver?.start()
        } catch {
            note("probe-failed \(error)")
            stop()
        }
    }

    private func makeDriver(length: Int64) -> BackgroundSessionDriver {
        let counter = counter
        return BackgroundSessionDriver(url: url, length: length, onBytes: { counter.store($0) }, onEvent: { [weak self] event in
            Task { @MainActor in self?.note(event) }
        })
    }

    private func submitContinuedTask() {
        let identifier = "com.halderworks.ferry.bgspike.download.\(UUID().uuidString.prefix(8))"
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
            guard let task = task as? BGContinuedProcessingTask else { return }
            nonisolated(unsafe) let handed = task
            MainActor.assumeIsolated { self?.attach(handed) }
        }
        note("continued-register \(registered)")
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: "Ferry spike", subtitle: "Measuring background download")
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
            note("continued-submitted")
        } catch {
            note("continued-submit-failed \(error)")
        }
    }

    private func attach(_ task: BGContinuedProcessingTask) {
        continuedTask = task
        // Progress is in MiB against a nominal 10 GiB, so it advances only when bytes arrive.
        task.progress.totalUnitCount = 10_240
        task.expirationHandler = { [weak self] in
            Task { @MainActor in
                self?.note("continued-expired")
                self?.continuedTask?.setTaskCompleted(success: false)
                self?.continuedTask = nil
            }
        }
        note("continued-running")
    }

    private func observe() {
        let center = NotificationCenter.default
        let pairs: [(Notification.Name, String, String)] = [
            (UIApplication.didEnterBackgroundNotification, "background", "enter-background"),
            (UIApplication.willEnterForegroundNotification, "active", "enter-foreground"),
            (UIApplication.protectedDataWillBecomeUnavailableNotification, "locked", "device-locked"),
            (UIApplication.protectedDataDidBecomeAvailableNotification, "background", "device-unlocked"),
        ]
        for (name, state, event) in pairs {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if event != "device-unlocked" || self.appState == "locked" { self.appState = state }
                    self.note(event)
                    if event == "enter-foreground" { self.driver?.refresh() }
                }
            })
        }
    }
}
