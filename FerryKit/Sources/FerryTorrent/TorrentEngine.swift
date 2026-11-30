import FerryKit
import Foundation

/// Runs the store's torrent downloads through one libtorrent session, as DownloadEngine runs
/// the web ones: a queued torrent is added, its progress is written to its row each beat, and
/// once every wanted byte is checked its content moves into `directory` and the row completes.
/// Web downloads take slots first: a torrent starts only in a slot `freeSlots` reports free, and
/// gives its slot back, waiting in the queue again, when a web download needs it.
/// Resume data is saved when a torrent stops and every 30 s while it runs, so a restart trusts
/// what arrived instead of checking every piece again.
/// Files the owner skips are never fetched: the choice is kept beside the resume data and
/// applied as soon as the torrent's file list is known.
/// A finished torrent is shared from where it was placed, outside the slots, until it has sent
/// its goal; its row keeps the goal, so sharing carries on after a relaunch.
public actor TorrentEngine {
    public nonisolated let directory: URL
    private let store: Store
    private let partials: URL
    private let session: TorrentSession
    /// Whether this engine may use the local network at all; tests run on loopback without it.
    private let discovery: Bool
    private let onEvent: @Sendable (String) -> Void
    /// Each torrent as written when it finishes or fails, as the web engine's `onNotice`.
    private let onNotice: @Sendable (DownloadRecord, NotificationRule.Kind) -> Void
    private let saveTarget: @Sendable () -> DownloadEngine.SaveTarget
    private let freeSlots: @Sendable () -> Int
    private let speedLimit: @Sendable () -> Int64?
    private let seedGoal: @Sendable () -> Double?
    private let seedingAllowed: @Sendable () -> Bool
    private let extraTrackers: @Sendable () -> [String]
    /// Finished torrents being shared, apart from the slots, which count downloads only.
    private var seeders: [Int64: Int32] = [:]
    /// The owner's folders a shared torrent is read from, held open while it is shared.
    private var scoped: [Int64: URL] = [:]
    private var appliedLimit: Int64? = nil
    /// The session's id for each download it holds.
    private var handles: [Int64: Int32] = [:]
    /// Held torrents in the order they started, for choosing who gives a slot back.
    private var started: [Int64] = []
    private var beat: Task<Void, Never>?
    private var beats = 0
    /// Why the queue waits (no connection, cellular with it off, Low Power Mode), as the web
    /// engine waits; torrents give their slots back and wait with it.
    private var hold: QueueHold?
    /// Ferry is off screen with nothing keeping it running: iOS will suspend it and close every
    /// socket, so torrents step aside with their resume data rather than die mid-write.
    private var away = false
    /// Add's file-list fetches by info hash. A download of the same torrent takes over from its
    /// fetch: libtorrent holds a torrent once, and would hand the download the fetch's handle,
    /// which the fetch then removed as it ended.
    private var fetching: [String: Int32] = [:]
    /// Placed in the save folder but not yet recorded as finished: the write is tried again each
    /// beat, and the torrent is never added again meanwhile, which would fetch it a second time.
    private var placed: [Int64: @Sendable (inout DownloadRecord) -> Void] = [:]
    /// Running torrents whose chosen files libtorrent has been told.
    private var chosen: Set<Int64> = []

    /// `listen` is a libtorrent listen-interfaces string; tests use loopback with discovery off.
    /// Discovery on the local network waits for the first torrent, since it prompts for access.
    /// `freeSlots` is how many downloads may run besides the web ones (the app passes Downloads
    /// at once less the running web downloads); `saveTarget` is where finished ones go.
    public init(store: Store, directory: URL, partials: URL, listen: String = "0.0.0.0:0,[::]:0",
                discovery: Bool = true,
                saveTarget: @escaping @Sendable () -> DownloadEngine.SaveTarget = { .ferry },
                freeSlots: @escaping @Sendable () -> Int = { .max },
                speedLimit: @escaping @Sendable () -> Int64? = { nil },
                seedGoal: @escaping @Sendable () -> Double? = { nil },
                seedingAllowed: @escaping @Sendable () -> Bool = { true },
                extraTrackers: @escaping @Sendable () -> [String] = { [] },
                onNotice: @escaping @Sendable (DownloadRecord, NotificationRule.Kind) -> Void = { _, _ in },
                onEvent: @escaping @Sendable (String) -> Void = { _ in }) throws {
        self.store = store
        self.directory = directory
        self.partials = partials
        self.saveTarget = saveTarget
        self.freeSlots = freeSlots
        self.speedLimit = speedLimit
        self.seedGoal = seedGoal
        self.seedingAllowed = seedingAllowed
        self.extraTrackers = extraTrackers
        self.onEvent = onEvent
        self.onNotice = onNotice
        self.discovery = discovery
        session = try TorrentSession(listen: listen, discovery: discovery)
    }

    /// The .torrent files Ferry was given, by info hash (TorrentFiles).
    public nonisolated var library: URL { partials.appending(path: "torrents", directoryHint: .isDirectory) }

    /// Where a torrent's files gather until it finishes: inside the app, out of Files' reach.
    public nonisolated func partialFolder(for downloadID: Int64) -> URL {
        partials.appending(path: "t\(downloadID)", directoryHint: .isDirectory)
    }

    /// A stopped torrent's saved state: which pieces arrived, its file list and its peers.
    public nonisolated func resumeFile(for downloadID: Int64) -> URL {
        partials.appending(path: "resume", directoryHint: .isDirectory).appending(path: "\(downloadID).fastresume")
    }

    /// Everything kept for an unfinished torrent that is being removed: its partial files and
    /// its resume data. Best effort: what is left behind is only wasted space.
    public nonisolated func discard(_ downloadID: Int64) {
        try? FileManager.default.removeItem(at: partialFolder(for: downloadID))
        try? FileManager.default.removeItem(at: resumeFile(for: downloadID))
        try? FileManager.default.removeItem(at: choiceFile(for: downloadID))
    }

    /// Which of a torrent's files the owner wants, in the torrent's order, when they chose.
    public nonisolated func choiceFile(for downloadID: Int64) -> URL {
        partials.appending(path: "resume", directoryHint: .isDirectory).appending(path: "\(downloadID).files")
    }

    /// The owner's choice of files, or nil when they never chose and every file is wanted.
    public nonisolated func wanted(_ downloadID: Int64) -> [Bool]? {
        guard let data = try? Data(contentsOf: choiceFile(for: downloadID)) else { return nil }
        return try? JSONDecoder().decode([Bool].self, from: data)
    }

    /// Keeps the owner's choice, before the torrent starts or while it runs. At least one file
    /// stays wanted, since a torrent with none would finish with nothing to place.
    public func choose(_ downloadID: Int64, wanted: [Bool]) throws {
        try keepChoice(downloadID, wanted: wanted)
        chosen.remove(downloadID)
        if let handle = handles[downloadID] { applyChoice(downloadID, handle) }
    }

    /// Writes the choice without applying it, for a torrent not yet started: it is applied as
    /// the torrent is added. The Add sheet keeps it this way before the queue can start it.
    public nonisolated func keepChoice(_ downloadID: Int64, wanted: [Bool]) throws {
        guard wanted.contains(true) else { throw TorrentFailure.noFileChosen }
        let file = choiceFile(for: downloadID)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(wanted).write(to: file, options: .atomic)
    }

    /// A running or shared torrent's trackers and how each last answered; nil otherwise.
    public func trackers(_ downloadID: Int64) -> [TrackerInfo]? {
        guard let handle = handles[downloadID] ?? seeders[downloadID] else { return nil }
        return try? session.trackers(handle)
    }

    /// A running torrent's files and how much of each arrived; nil until its file list is known
    /// or when it is not running.
    public func files(_ downloadID: Int64) -> [TorrentFile]? {
        guard let handle = handles[downloadID] else { return nil }
        return try? session.files(handle)
    }

    private func applyChoice(_ id: Int64, _ handle: Int32) {
        guard !chosen.contains(id), let wanted = wanted(id) else { return }
        do {
            try session.setWanted(handle, wanted)
            chosen.insert(id)
        } catch {
            // Throws until the file list arrives; the next beat tries again.
        }
    }

    /// The queue's hold, from the same rule as web downloads: while it holds, running torrents
    /// go back to wait, and nothing is shared with no connection or in Low Power Mode.
    public func setHold(_ hold: QueueHold?) {
        guard hold != self.hold else { return }
        self.hold = hold
        onEvent("torrent-hold \(hold.map { "\($0)" } ?? "none")")
        start()
        tick()
    }

    /// Ferry left the screen with no keep-alive (true), or came back (false). Away, running
    /// torrents go back to the queue and sharing stops, all before iOS suspends the store; back,
    /// they carry on from their resume data (spec: torrents pause when Ferry leaves).
    public func setAway(_ away: Bool) {
        guard away != self.away else { return }
        self.away = away
        onEvent("torrent-away \(away)")
        start()
        tick()
    }

    /// A magnet's file list before it is queued, for Add (PLAN.md Phase 4): fetched from peers with
    /// no piece requested, kept in the library as a .torrent so it is never fetched twice, and
    /// returned. `peers` hears how many answered, every half second. Throws when cancelled, when
    /// the same torrent already runs here, or when no peer sent it within `timeout`.
    public func fetchMetadata(magnet: String, timeout: Duration = .seconds(180),
                              peers: @Sendable (Int) -> Void) async throws -> URL {
        let hash = try TorrentSession.parse(magnet: magnet).infoHash
        if let kept = TorrentFiles.kept(infoHash: hash, in: library) { return kept }
        let folder = partials.appending(path: "metadata-\(hash)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let handle = try session.addMagnetForMetadata(magnet, savePath: folder.path)
        fetching[hash] = handle
        defer {
            // Unless a download took it over, which removed it already.
            if fetching[hash] == handle {
                fetching[hash] = nil
                _ = session.remove(handle, deleteFiles: true)
            }
            // Best effort: in upload mode nothing was written, so only the empty folder is left.
            try? FileManager.default.removeItem(at: folder)
        }
        for peer in TorrentFiles.peerHints(in: magnet) {
            do {
                try session.connectPeer(handle, ip: peer.ip, port: peer.port)
            } catch {
                onEvent("torrent-metadata-peer-hint-failed \(error)")
            }
        }
        // Add is where the torrent first meets the network, so iOS asks about the local one here.
        if discovery, !session.localDiscovery {
            session.localDiscovery = true
            onEvent("torrent-local-discovery on")
        }
        let extra = extraTrackers()
        if !extra.isEmpty { try? session.addTrackers(handle, extra, tier: TrackerList.tier) }
        let deadline = ContinuousClock.now + timeout
        while true {
            try Task.checkCancellation()
            guard fetching[hash] == handle else { throw CancellationError() }
            guard let status = session.status(handle) else { throw TorrentError(description: "the torrent was dropped") }
            if status.hasMetadata {
                try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
                let kept = library.appending(path: "\(hash).torrent")
                try session.saveTorrentFile(handle, to: kept.path)
                return kept
            }
            peers(Int(status.numPeers))
            guard ContinuousClock.now < deadline else { throw TorrentError(description: "no one sharing it answered") }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    /// The network changed (Wi-Fi to cellular, say): sockets bound to the old address are opened
    /// again rather than left to time out.
    public func networkChanged() {
        guard !handles.isEmpty || !seeders.isEmpty else { return }
        if !session.reopenSockets() { onEvent("torrent-reopen-failed") }
    }

    public var runningIDs: [Int64] { Array(handles.keys) }
    public var localDiscovery: Bool { session.localDiscovery }
    public var seedingIDs: [Int64] { Array(seeders.keys) }

    /// The port peers reach this session on.
    public nonisolated var listenPort: Int { session.listenPort }

    /// The owner's Stop sharing: each stops now and is not shared again.
    public func stopSharing(_ ids: [Int64]) {
        for id in ids { stopSharing(id, because: "owner") }
    }

    /// Saves every running torrent's resume data now, as the app does on leaving the screen,
    /// since iOS may end it without another word.
    public func saveAll() {
        for (id, handle) in handles { save(id, handle) }
    }

    private func save(_ id: Int64, _ handle: Int32) {
        do {
            let file = resumeFile(for: id)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try session.saveResume(handle, to: file.path)
        } catch {
            onEvent("torrent-resume-save-failed id=\(id) \(error)")
        }
    }

    /// Fills the free slots from the queue, interrupted torrents first, and keeps the beat while
    /// any torrent runs or waits, so one waiting for a slot starts when a slot frees.
    public func start() {
        applyLimit()
        let waiting = fill()
        shareFinished()
        if beat == nil, !handles.isEmpty || !seeders.isEmpty || waiting {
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
        let slots = hold == nil && !away ? max(0, freeSlots()) : 0
        while handles.count > slots, let youngest = started.last {
            onEvent("torrent-yielded id=\(youngest)")
            try? halt([youngest]) { $0.state = .queued }
        }
        // `active` with no handle was running when the app last stopped; it goes first.
        let candidates = rows.filter { $0.state == .active } + rows.filter { $0.state == .queued }
        for record in candidates where handles.count < slots {
            guard let id = record.id, handles[id] == nil, placed[id] == nil, record.startAllowed(freeSpace: nil) else { continue }
            add(record, id: id)
        }
        return rows.contains { $0.id.map { handles[$0] == nil } ?? false }
    }

    /// Shares the finished torrents whose rows keep a goal, lets go of those whose rows no
    /// longer do (stopped, or removed), and of every one while sharing is not allowed, such as
    /// on cellular; their rows keep the goal, so they are shared again when it is.
    private func shareFinished() {
        let rows: [DownloadRecord]
        do {
            rows = try store.downloads(matching: .seeding)
        } catch {
            onEvent("torrent-seed-read-failed \(error)")
            return
        }
        // Cellular is the owner's Share on cellular; no connection and Low Power Mode stop it.
        let allowed = seedingAllowed() && hold != .noConnection && hold != .lowPower && !away
        let wanted = allowed ? Set(rows.compactMap(\.id)) : []
        for (id, handle) in seeders where !wanted.contains(id) { unshare(id, handle) }
        for record in rows {
            guard let id = record.id, wanted.contains(id) else { continue }
            if let handle = seeders[id] {
                share(record, id: id, handle: handle)
            } else {
                startSharing(record, id: id)
            }
        }
    }

    private func startSharing(_ record: DownloadRecord, id: Int64) {
        let resume = resumeFile(for: id)
        var folder = directory
        if let bookmark = record.folder {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale) else {
                return stopSharing(id, because: "folder-unavailable")
            }
            if url.startAccessingSecurityScopedResource() { scoped[id] = url }
            folder = url
        }
        do {
            let handle = try session.addResume(resume.path, savePath: folder.path)
            seeders[id] = handle
            let extra = extraTrackers()
            if !extra.isEmpty { try? session.addTrackers(handle, extra, tier: TrackerList.tier) }  // best effort, as for a download
        } catch {
            stopSharing(id, because: "\(error)")
        }
    }

    /// One beat of a shared torrent: what it sent, and whether it reached its goal or lost its files.
    private func share(_ record: DownloadRecord, id: Int64, handle: Int32) {
        guard let status = session.status(handle) else { return }
        if !status.error.isEmpty {
            // Moved or deleted in Files, say: there is nothing left to share.
            return stopSharing(id, because: status.error)
        }
        let size = record.totalBytes ?? status.totalWanted
        if let goal = record.seedGoal, goal > 0, size > 0, Double(status.totalUpload) >= goal * Double(size) {
            _ = try? store.update(id) { $0.uploadedBytes = status.totalUpload }
            return stopSharing(id, because: "goal")
        }
        do {
            try store.update(id) {
                $0.uploadedBytes = status.totalUpload
                $0.peers = Int(status.numPeers)
            }
        } catch {
            onEvent("torrent-progress-failed id=\(id) \(error)")
        }
    }

    /// Ends sharing for good: the row loses its goal and the resume data goes.
    private func stopSharing(_ id: Int64, because reason: String) {
        if let handle = seeders[id] { unshare(id, handle) }
        onEvent("torrent-seed-stopped id=\(id) \(reason)")
        do {
            try store.update(id) {
                $0.seedGoal = nil
                $0.seedingSince = nil
                $0.peers = 0
            }
        } catch {
            onEvent("torrent-seed-record-failed id=\(id) \(error)")
        }
        // Best effort: resume data left behind is only wasted space.
        try? FileManager.default.removeItem(at: resumeFile(for: id))
    }

    private func unshare(_ id: Int64, _ handle: Int32) {
        _ = session.remove(handle, deleteFiles: false)
        seeders[id] = nil
        scoped.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
        _ = try? store.update(id) { $0.peers = 0 }  // best effort: a count of peers no one is connected to
    }

    private func add(_ record: DownloadRecord, id: Int64) {
        do {
            let folder = partialFolder(for: id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // Resume data trusts what arrived; a kept .torrent brings its file list; a bare
            // magnet asks peers for it.
            let hash = (try? TorrentSession.parse(magnet: record.url))?.infoHash ?? ""
            if let fetch = fetching.removeValue(forKey: hash) {
                _ = session.remove(fetch, deleteFiles: true)
                onEvent("torrent-metadata-taken-over id=\(id)")
            }
            let resume = resumeFile(for: id)
            var handle: Int32?
            if FileManager.default.fileExists(atPath: resume.path) {
                do {
                    handle = try session.addResume(resume.path, savePath: folder.path)
                } catch {
                    // Unreadable resume data costs a recheck, never the download.
                    onEvent("torrent-resume-unreadable id=\(id) \(error)")
                    try? FileManager.default.removeItem(at: resume)
                }
            }
            if handle == nil, let kept = TorrentFiles.kept(infoHash: hash, in: library) {
                handle = try session.addTorrentFile(kept.path, savePath: folder.path)
            }
            let added = try handle ?? session.addMagnet(record.url, savePath: folder.path)
            for peer in TorrentFiles.peerHints(in: record.url) {
                do {
                    try session.connectPeer(added, ip: peer.ip, port: peer.port)
                } catch {
                    onEvent("torrent-peer-hint-failed id=\(id) \(error)")
                }
            }
            handles[id] = added
            started.append(id)
            // The first torrent is where iOS's Local Network question makes sense, not launch.
            if discovery, !session.localDiscovery {
                session.localDiscovery = true
                onEvent("torrent-local-discovery on")
            }
            let extra = extraTrackers()
            if !extra.isEmpty {
                do {
                    try session.addTrackers(added, extra, tier: TrackerList.tier)
                } catch {
                    // The torrent's own trackers, DHT and peer exchange still find peers.
                    onEvent("torrent-extra-trackers-failed id=\(id) \(error)")
                }
            }
            // Before a byte arrives when the file list came with it, so a skipped file is never begun.
            applyChoice(id, added)
            do {
                try store.update(id) {
                    $0.state = .active
                    $0.lastError = nil
                    $0.attempts += 1
                    if $0.startedAt == nil { $0.startedAt = Date() }
                }
            } catch {
                // A torrent running behind a row that does not say so would never be stopped.
                drop(id, added)
                throw error
            }
        } catch {
            fail(id, error)
        }
    }

    /// One beat: each torrent's bytes and name to its row; a finished one to the save folder;
    /// then the slots, which a web download may have taken or freed since.
    public func tick() {
        applyLimit()
        for (id, record) in placed {
            do {
                let finished = try store.update(id, record)
                placed[id] = nil
                onEvent("torrent-finished id=\(id)")
                if let finished { onNotice(finished, .finished) }
            } catch {
                onEvent("torrent-finish-record-failed id=\(id) \(error)")
            }
        }
        beats += 1
        if beats % 30 == 0 { saveAll() }
        for (id, handle) in handles {
            guard let status = session.status(handle) else { continue }
            if !status.error.isEmpty {
                drop(id, handle)
                fail(id, TorrentFailure.libtorrent(status.error))
                continue
            }
            if status.hasMetadata { applyChoice(id, handle) }
            // Finished means every wanted byte arrived and was checked against its piece hash;
            // only a torrent with no file skipped also counts as seeding.
            if status.hasMetadata, chosen.contains(id) || wanted(id) == nil, status.totalWanted > 0,
               status.totalDone >= status.totalWanted, status.isFinished {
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
        shareFinished()
        if !fill(), handles.isEmpty, placed.isEmpty, seeders.isEmpty {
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
            save(id, handle)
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
        // Shared from where it lands, which takes its resume data with every piece.
        // The owner's choice in Add, when made, before Settings' (PLAN.md Phase 4).
        let chosen = ((try? store.download(id)) ?? nil)?.seedGoal
        let goal = chosen.map { $0 < 0 ? nil : $0 } ?? seedGoal()
        if goal != nil { save(id, handle) }
        drop(id, handle)
        let preferred = FileName.sanitize(name)
        do {
            let placed = try DownloadEngine.place(partialFolder(for: id).appending(path: name), preferred: preferred,
                                                  target: saveTarget(), directory: directory, onEvent: onEvent)
            // Shared only under the name libtorrent knows it by: a numbered name on a clash
            // would have it look for files that are not there.
            let shares = goal != nil && placed.name == name && FileManager.default.fileExists(atPath: resumeFile(for: id).path)
            if goal != nil, !shares { onEvent("torrent-seed-skipped id=\(id) placed-as=\(placed.name)") }
            // Best effort: an empty partial folder left behind is only a directory entry.
            if shares {
                try? FileManager.default.removeItem(at: partialFolder(for: id))
                try? FileManager.default.removeItem(at: choiceFile(for: id))
            } else {
                discard(id)
            }
            let finished = Date()
            let record: @Sendable (inout DownloadRecord) -> Void = {
                $0.state = .completed
                $0.finishedAt = finished
                $0.fileName = placed.name
                $0.folder = placed.folder
                $0.folderMissed = placed.missed
                $0.receivedBytes = bytes
                $0.totalBytes = bytes
                $0.peers = 0
                // A torrent can finish within one beat, before any progress wrote its hash.
                if !infoHash.isEmpty { $0.infoHash = infoHash }
                $0.seedGoal = shares ? goal : nil
                $0.seedingSince = shares ? finished : nil
            }
            do {
                let finished = try store.update(id, record)
                onEvent("torrent-finished id=\(id)")
                if let finished { onNotice(finished, .finished) }
            } catch {
                // The file is in place; only the row is behind, so the next beat writes it.
                self.placed[id] = record
                onEvent("torrent-finish-record-failed id=\(id) \(error)")
            }
        } catch {
            fail(id, error)
        }
    }

    private func drop(_ id: Int64, _ handle: Int32) {
        _ = session.remove(handle, deleteFiles: false)
        handles[id] = nil
        chosen.remove(id)
        started.removeAll { $0 == id }
    }

    private func fail(_ id: Int64, _ error: Error) {
        do {
            let failed = try store.update(id) {
                $0.state = .failed
                $0.lastError = String(describing: error)
            }
            if let failed { onNotice(failed, .needsAttention) }
        } catch {
            onEvent("torrent-record-failure-failed id=\(id) \(error)")
        }
    }
}

public enum TorrentFailure: Error, CustomStringConvertible {
    case libtorrent(String)
    case noFileChosen
    public var description: String {
        switch self {
        case .libtorrent(let reason): "torrent(\(reason))"
        case .noFileChosen: "torrent(no file chosen)"
        }
    }
}
