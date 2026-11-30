import FerryKit
import Foundation

/// Runs the store's torrent downloads through one libtorrent session, as DownloadEngine runs
/// the web ones: a queued torrent is added, its progress is written to its row each beat, and
/// once every wanted byte is checked its content moves into `directory` and the row completes.
/// Web downloads take slots first: a torrent starts only in a slot `freeSlots` reports free, and
/// gives its slot back, waiting in the queue again, when a web download needs it.
/// Not yet: seeding (the torrent leaves the session when it finishes), resume data (a paused
/// torrent is rechecked from its partial files) and file choice.
public actor TorrentEngine {
    public nonisolated let directory: URL
    private let store: Store
    private let partials: URL
    private let session: TorrentSession
    private let onEvent: @Sendable (String) -> Void
    private let saveTarget: @Sendable () -> DownloadEngine.SaveTarget
    private let freeSlots: @Sendable () -> Int
    private let speedLimit: @Sendable () -> Int64?
    private var appliedLimit: Int64? = nil
    /// The session's id for each download it holds.
    private var handles: [Int64: Int32] = [:]
    /// Held torrents in the order they started, for choosing who gives a slot back.
    private var started: [Int64] = []
    private var beat: Task<Void, Never>?

    /// `listen` is a libtorrent listen-interfaces string; tests use loopback with discovery off.
    /// `freeSlots` is how many downloads may run besides the web ones (the app passes Downloads
    /// at once less the running web downloads); `saveTarget` is where finished ones go.
    public init(store: Store, directory: URL, partials: URL, listen: String = "0.0.0.0:0,[::]:0",
                discovery: Bool = true,
                saveTarget: @escaping @Sendable () -> DownloadEngine.SaveTarget = { .ferry },
                freeSlots: @escaping @Sendable () -> Int = { .max },
                speedLimit: @escaping @Sendable () -> Int64? = { nil },
                onEvent: @escaping @Sendable (String) -> Void = { _ in }) throws {
        self.store = store
        self.directory = directory
        self.partials = partials
        self.saveTarget = saveTarget
        self.freeSlots = freeSlots
        self.speedLimit = speedLimit
        self.onEvent = onEvent
        session = try TorrentSession(listen: listen, discovery: discovery)
    }

    /// The .torrent files Ferry was given, by info hash (TorrentFiles).
    public nonisolated var library: URL { partials.appending(path: "torrents", directoryHint: .isDirectory) }

    /// Where a torrent's files gather until it finishes: inside the app, out of Files' reach.
    public nonisolated func partialFolder(for downloadID: Int64) -> URL {
        partials.appending(path: "t\(downloadID)", directoryHint: .isDirectory)
    }

    public var runningIDs: [Int64] { Array(handles.keys) }

    /// Fills the free slots from the queue, interrupted torrents first, and keeps the beat while
    /// any torrent runs or waits, so one waiting for a slot starts when a slot frees.
    public func start() {
        applyLimit()
        let waiting = fill()
        if beat == nil, !handles.isEmpty || waiting {
            beat = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    await self?.tick()
                }
            }
        }
    }

    /// The owner's limit, or this engine's share of it, applied when it changes.
    private func applyLimit() {
        let limit = speedLimit()
        guard limit != appliedLimit else { return }
        appliedLimit = limit
        session.setRateLimits(upload: 0, download: Int(clamping: limit ?? 0))
    }

    /// Starts torrents into free slots and gives back the youngest when there are too few;
    /// returns whether any still waits for a slot.
    @discardableResult
    private func fill() -> Bool {
        let rows: [DownloadRecord]
        do {
            rows = try store.unfinished().filter { $0.kind == .torrent && ($0.state == .queued || $0.state == .active) }
        } catch {
            onEvent("torrent-read-failed \(error)")
            return false
        }
        let slots = max(0, freeSlots())
        while handles.count > slots, let youngest = started.last {
            onEvent("torrent-yielded id=\(youngest)")
            try? halt([youngest]) { $0.state = .queued }
        }
        // `active` with no handle was running when the app last stopped; it goes first.
        let candidates = rows.filter { $0.state == .active } + rows.filter { $0.state == .queued }
        for record in candidates where handles.count < slots {
            guard let id = record.id, handles[id] == nil, record.startAllowed(freeSpace: nil) else { continue }
            add(record, id: id)
        }
        return rows.contains { $0.id.map { handles[$0] == nil } ?? false }
    }

    private func add(_ record: DownloadRecord, id: Int64) {
        do {
            let folder = partialFolder(for: id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // A kept .torrent brings its file list; a bare magnet asks peers for it.
            let hash = (try? TorrentSession.parse(magnet: record.url))?.infoHash ?? ""
            if let kept = TorrentFiles.kept(infoHash: hash, in: library) {
                let handle = try session.addTorrentFile(kept.path, savePath: folder.path)
                for peer in TorrentFiles.peerHints(in: record.url) {
                    do {
                        try session.connectPeer(handle, ip: peer.ip, port: peer.port)
                    } catch {
                        onEvent("torrent-peer-hint-failed id=\(id) \(error)")
                    }
                }
                handles[id] = handle
            } else {
                handles[id] = try session.addMagnet(record.url, savePath: folder.path)
            }
            started.append(id)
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

    /// One beat: each torrent's bytes and name to its row; a finished one to the save folder;
    /// then the slots, which a web download may have taken or freed since.
    public func tick() {
        applyLimit()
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
        if !fill(), handles.isEmpty {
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
            let placed = try DownloadEngine.place(partialFolder(for: id).appending(path: name), preferred: preferred,
                                                  target: saveTarget(), directory: directory, onEvent: onEvent)
            // Best effort: an empty partial folder left behind is only a directory entry.
            try? FileManager.default.removeItem(at: partialFolder(for: id))
            try store.update(id) {
                $0.state = .completed
                $0.finishedAt = Date()
                $0.fileName = placed.name
                $0.folder = placed.folder
                $0.folderMissed = placed.missed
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
        started.removeAll { $0 == id }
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
