import FerryKit
import Foundation

/// Runs the store's torrent downloads through one libtorrent session, as DownloadEngine runs
/// the web ones: a queued torrent is added, its progress is written to its row each beat, and
/// once every wanted byte is checked its content moves into `directory` and the row completes.
/// Phase 4 slice 2: no seeding yet (the torrent leaves the session when it finishes), no
/// resume data (a paused torrent is rechecked from its partial files), and no file choice.
public actor TorrentEngine {
    public nonisolated let directory: URL
    private let store: Store
    private let partials: URL
    private let session: TorrentSession
    private let onEvent: @Sendable (String) -> Void
    /// The session's id for each download it holds.
    private var handles: [Int64: Int32] = [:]
    private var beat: Task<Void, Never>?

    /// `listen` is a libtorrent listen-interfaces string; tests use loopback with discovery off.
    public init(store: Store, directory: URL, partials: URL, listen: String = "0.0.0.0:0,[::]:0",
                discovery: Bool = true, onEvent: @escaping @Sendable (String) -> Void = { _ in }) throws {
        self.store = store
        self.directory = directory
        self.partials = partials
        self.onEvent = onEvent
        session = try TorrentSession(listen: listen, discovery: discovery)
    }

    /// Where a torrent's files gather until it finishes: inside the app, out of Files' reach.
    public nonisolated func partialFolder(for downloadID: Int64) -> URL {
        partials.appending(path: "t\(downloadID)", directoryHint: .isDirectory)
    }

    public var runningIDs: [Int64] { Array(handles.keys) }

    /// Adds every queued or interrupted torrent the session does not hold, and keeps the beat.
    public func start() {
        let rows: [DownloadRecord]
        do {
            rows = try store.unfinished()
        } catch {
            onEvent("torrent-read-failed \(error)")
            return
        }
        for record in rows where record.kind == .torrent && (record.state == .queued || record.state == .active) {
            guard let id = record.id, handles[id] == nil else { continue }
            add(record, id: id)
        }
        if beat == nil, !handles.isEmpty {
            beat = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    await self?.tick()
                }
            }
        }
    }

    private func add(_ record: DownloadRecord, id: Int64) {
        do {
            let folder = partialFolder(for: id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            handles[id] = try session.addMagnet(record.url, savePath: folder.path)
            try store.update(id) {
                $0.state = .active
                $0.lastError = nil
                $0.attempts += 1
                if $0.startedAt == nil { $0.startedAt = Date() }
            }
        } catch {
            fail(id, error)
        }
    }

    /// One beat: each torrent's bytes and name to its row; a finished one to `directory`.
    public func tick() {
        for (id, handle) in handles {
            guard let status = session.status(handle) else { continue }
            if !status.error.isEmpty {
                drop(id, handle)
                fail(id, TorrentFailure.libtorrent(status.error))
                continue
            }
            // Finished means every wanted byte arrived and was checked against its piece hash.
            if status.hasMetadata, status.totalWanted > 0, status.totalDone >= status.totalWanted, status.isSeeding {
                finish(id, handle, name: status.name, bytes: status.totalWanted, infoHash: status.infoHash)
                continue
            }
            do {
                try store.update(id) {
                    $0.receivedBytes = status.totalDone
                    $0.peers = Int(status.numPeers)
                    $0.uploadedBytes = status.totalUpload
                    if !status.infoHash.isEmpty { $0.infoHash = status.infoHash }
                    if status.hasMetadata {
                        $0.totalBytes = status.totalWanted
                        if !status.name.isEmpty { $0.fileName = FileName.sanitize(status.name) }
                    }
                }
            } catch {
                onEvent("torrent-progress-failed id=\(id) \(error)")
            }
        }
        if handles.isEmpty {
            beat?.cancel()
            beat = nil
        }
    }

    /// Stops those of these it is running, keeping what arrived on disk, and applies `update` to
    /// each of their rows unless it already finished. Ids it does not hold are left alone, so the
    /// app can pass a mixed selection here and to DownloadEngine.halt, which updates every row.
    public func halt(_ ids: [Int64], update: (@Sendable (inout DownloadRecord) -> Void)? = nil) throws {
        var failure: Error?
        for id in ids {
            guard let handle = handles[id] else { continue }
            drop(id, handle)
            do {
                try store.update(id) {
                    $0.peers = 0
                    if $0.state != .completed { update?(&$0) }
                }
            } catch {
                failure = failure ?? error
            }
        }
        if let failure { throw failure }
    }

    private func finish(_ id: Int64, _ handle: Int32, name: String, bytes: Int64, infoHash: String) {
        drop(id, handle)
        let preferred = FileName.sanitize(name)
        do {
            let placed = try FileName.move(partialFolder(for: id).appending(path: name), preferred: preferred, into: directory)
            // Best effort: an empty partial folder left behind is only a directory entry.
            try? FileManager.default.removeItem(at: partialFolder(for: id))
            try store.update(id) {
                $0.state = .completed
                $0.finishedAt = Date()
                $0.fileName = placed
                $0.receivedBytes = bytes
                $0.totalBytes = bytes
                $0.peers = 0
                // A torrent can finish within one beat, before any progress wrote its hash.
                if !infoHash.isEmpty { $0.infoHash = infoHash }
            }
            onEvent("torrent-finished id=\(id)")
        } catch {
            fail(id, error)
        }
    }

    private func drop(_ id: Int64, _ handle: Int32) {
        _ = session.remove(handle, deleteFiles: false)
        handles[id] = nil
    }

    private func fail(_ id: Int64, _ error: Error) {
        do {
            try store.update(id) {
                $0.state = .failed
                $0.lastError = String(describing: error)
            }
        } catch {
            onEvent("torrent-record-failure-failed id=\(id) \(error)")
        }
    }
}

public enum TorrentFailure: Error, CustomStringConvertible {
    case libtorrent(String)
    public var description: String {
        switch self {
        case .libtorrent(let reason): "torrent(\(reason))"
        }
    }
}
