import Foundation

/// Runs the store's HTTP downloads one at a time, highest priority first, until the queue is
/// empty or `stop()` is called. Each download is written to `<id>` inside `partials`, a private
/// folder outside `directory`, and moved into `directory` under its probed, sanitized name only
/// once it is complete and, when a SHA-256 was supplied, matches it. Files and other apps never
/// see a half-written or unverified file.
public actor DownloadEngine {
    public struct Progress: Sendable, Equatable {
        public var downloadID: Int64
        public var receivedBytes: Int64
        public var totalBytes: Int64?
        /// Bytes of the finished file hashed so far; nil while bytes are still arriving.
        public var checkedBytes: Int64?
    }

    public struct Options: Sendable {
        public var connections = 8
        public var userAgent: String?
        public var configuration: URLSessionConfiguration = .ephemeral
        public var retryBaseDelay: Duration = .milliseconds(500)
        public var checkpointInterval: Duration = .seconds(1)

        public init() {}
    }

    private let store: Store
    public nonisolated let directory: URL
    /// Private: under Application Support in the app, never inside `directory`.
    public nonisolated let partials: URL
    private let options: Options
    private let onProgress: @Sendable (Progress) -> Void
    private let onEvent: @Sendable (String) -> Void
    private var current: SegmentedDownload?
    private var loop: Task<Void, Never>?
    private var stopping = false

    /// - Parameter onEvent: problems that do not stop a download but cost resumability, such as
    ///   a checkpoint the store refused, so the app can log them instead of losing them.
    public init(
        store: Store,
        directory: URL,
        partials: URL,
        options: Options = Options(),
        onProgress: @escaping @Sendable (Progress) -> Void = { _ in },
        onEvent: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.store = store
        self.directory = directory
        self.partials = partials
        self.options = options
        Self.adoptLegacyPartials(from: directory.appending(path: ".partial"), into: partials)
        self.onProgress = onProgress
        self.onEvent = onEvent
    }

    public nonisolated func partialFile(for downloadID: Int64) -> URL {
        partials.appending(path: "\(downloadID)")
    }

    /// Builds before this one kept partial files in `.partial` inside the visible folder; they
    /// move once, keeping their checkpoints valid. Best effort: a file that cannot move restarts.
    private static func adoptLegacyPartials(from legacy: URL, into partials: URL) {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: legacy.path) else { return }
        try? manager.createDirectory(at: partials, withIntermediateDirectories: true)
        for name in names {
            try? manager.moveItem(at: legacy.appending(path: name), to: partials.appending(path: name))
        }
        try? manager.removeItem(at: legacy)
    }

    /// Download again after a checksum mismatch: the unverified file and its checkpoint are
    /// deleted, so the next run fetches every byte instead of re-checking the same ones.
    public func downloadAgain(_ id: Int64) async throws {
        if runningID == id { await stop() }
        try removePartial(id)
        try store.replaceSegments([], for: id)
        try store.update(id) {
            $0.state = .queued
            $0.lastError = nil
            $0.receivedBytes = 0
        }
    }

    /// Keep anyway: the owner accepts a file that does not match its checksum. It moves into
    /// `directory` and completes, and `lastError` keeps the mismatch so Ferry never calls it verified.
    @discardableResult
    public func keepUnverified(_ id: Int64) throws -> String {
        guard let record = try store.download(id), record.state == .failed,
              record.lastError?.contains("checksumMismatch") == true else {
            throw DownloadError.checksumNotMismatched
        }
        let final = try moveToFinalName(partialFile(for: id), preferred: record.fileName ?? FileName.fallback)
        try store.replaceSegments([], for: id)
        try store.update(id) {
            $0.state = .completed
            $0.finishedAt = Date()
            $0.fileName = final
        }
        return final
    }

    private nonisolated func removePartial(_ id: Int64) throws {
        do {
            try FileManager.default.removeItem(at: partialFile(for: id))
        } catch CocoaError.fileNoSuchFile {
            // Already gone is the state wanted.
        }
    }

    /// Starts working through the queue unless it already is; returns at once.
    public func start() {
        guard loop == nil else { return }
        stopping = false
        loop = Task { await self.drain() }
    }

    /// Waits until the queue is empty or the engine was stopped.
    public func idle() async {
        await loop?.value
    }

    /// Cancels the running download after its last checkpoint is saved, and leaves it queued.
    public func stop() async {
        stopping = true
        current?.cancel()
        await loop?.value
    }

    /// The download the engine is running, if any, for a hand-off when the app loses time.
    public private(set) var runningID: Int64?

    private func drain() async {
        defer {
            loop = nil
            runningID = nil
        }
        while !stopping, let next = nextRunnable() {
            await run(next)
        }
    }

    private func nextRunnable() -> DownloadRecord? {
        // A download left `active` was interrupted by a kill or an expiry; it resumes first.
        let all = (try? store.downloads()) ?? []
        return all.first { $0.kind == .http && $0.state == .active } ?? all.first { $0.kind == .http && $0.state == .queued }
    }

    private func run(_ record: DownloadRecord) async {
        guard let id = record.id, let url = URL(string: record.url) else { return }
        runningID = id
        do {
            try store.update(id) {
                $0.state = .active
                $0.lastError = nil
                $0.serverReply = nil
                $0.attempts += 1
                if $0.startedAt == nil { $0.startedAt = Date() }
            }
            try FileManager.default.createDirectory(at: partialFile(for: id).deletingLastPathComponent(), withIntermediateDirectories: true)
            var fileName = record.fileName
            if fileName == nil {
                let session = URLSession(configuration: options.configuration)
                defer { session.finishTasksAndInvalidate() }
                let probe = try await Probe.run(url, session: session)
                fileName = probe.fileName
                try store.update(id) { $0.fileName = probe.fileName; $0.totalBytes = probe.length }
            }
            let store = self.store
            let onProgress = self.onProgress
            let onEvent = self.onEvent
            let total = try store.download(id)?.totalBytes
            let download = SegmentedDownload(
                url: url,
                destination: partialFile(for: id),
                connections: options.connections,
                configuration: options.configuration,
                resume: try store.checkpoint(for: id),
                checkpointInterval: options.checkpointInterval,
                userAgent: options.userAgent,
                retryBaseDelay: options.retryBaseDelay,
                sha256: record.sha256,
                progress: { bytes in onProgress(Progress(downloadID: id, receivedBytes: bytes, totalBytes: total)) },
                checking: { hashed in onProgress(Progress(downloadID: id, receivedBytes: total ?? hashed, totalBytes: total, checkedBytes: hashed)) },
                checkpoint: { checkpoint in
                    // The download goes on, but a resume would repeat everything since the last
                    // saved checkpoint, so the failure is reported rather than dropped.
                    do {
                        try store.saveCheckpoint(checkpoint, for: id)
                    } catch {
                        onEvent("checkpoint-save-failed id=\(id) \(error)")
                    }
                }
            )
            current = download
            if stopping { download.cancel() }
            let stats = try await download.run()
            current = nil
            let final = try moveToFinalName(partialFile(for: id), preferred: fileName ?? FileName.fallback)
            try store.replaceSegments([], for: id)
            try store.update(id) {
                $0.state = .completed
                $0.finishedAt = Date()
                $0.fileName = final
                $0.receivedBytes = stats.bytes
                $0.totalBytes = stats.bytes
            }
        } catch is CancellationError {
            current = nil
            try? store.update(id) { $0.state = .queued }
        } catch {
            current = nil
            try? store.update(id) {
                $0.state = .failed
                $0.lastError = String(describing: error)
            }
        }
    }

    /// Moves a finished file to `preferred`, or `preferred 2.ext`, `preferred 3.ext` and so on
    /// when the name is taken, so a new download never overwrites an older one.
    private func moveToFinalName(_ source: URL, preferred: String) throws -> String {
        let stem = (preferred as NSString).deletingPathExtension
        let ext = (preferred as NSString).pathExtension
        var attempt = 1
        while true {
            let name = attempt == 1 ? preferred : "\(stem) \(attempt)" + (ext.isEmpty ? "" : ".\(ext)")
            let target = directory.appending(path: name)
            do {
                try FileManager.default.moveItem(at: source, to: target)
                return name
            } catch CocoaError.fileWriteFileExists {
                attempt += 1
            }
        }
    }
}
