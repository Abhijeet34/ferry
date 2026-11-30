import FerryKit
import FerryTorrent
import Foundation
import os
import SwiftUI

/// Intervals the device performance test reads (UITests/FerryPerformanceTests.swift).
let signposter = OSSignposter(subsystem: "com.halderworks.ferry", category: "perf")

/// Everything the screens show, refreshed on one beat a second so every number on screen
/// changes together (PLAN.md, Phase 3a), and right away after anything the owner does.
@MainActor
@Observable
final class AppModel {
    nonisolated static let appGroup = "group.com.halderworks.ferry"
    static let shared = AppModel()
    static let pageSize = 100

    private(set) var queue: [DownloadRecord] = []
    private(set) var finished: [DownloadRecord] = []
    private(set) var finishedComplete = false
    private(set) var counts: [Store.Filter: Int] = [:]
    /// The latest reading for each download that is moving, keyed by id.
    private(set) var readings: [Int64: LiveMeter.Reading] = [:]
    /// Whole percent of the finished file hashed, for a download being checked against its SHA-256.
    private(set) var checking: [Int64: Int] = [:]
    /// The whole queue as one reading, for the line under the Queue title.
    private(set) var queueReading = LiveMeter.Reading(received: 0, total: nil)
    private(set) var failure: String?
    /// A removal waiting out its five seconds of Undo.
    private(set) var pendingRemoval: PendingRemoval?
    /// The download whose Remove is waiting for the owner's choice; one dialog serves every screen.
    var confirmingRemoval: DownloadRecord? {
        didSet { if let confirmingRemoval { removalSubject = confirmingRemoval } }
    }
    /// The last download asked about, kept after the dialog closes: read from the cleared
    /// question, the closing sheet flashed "Remove this download? Nothing has downloaded yet."
    private(set) var removalSubject: DownloadRecord?
    /// Counts removals committed, so Finished's totals, read from the store, read again then.
    private(set) var removals = 0
    /// Counts downloads that finished while Ferry watched, for the one arrival haptic each.
    private(set) var arrivals = 0
    /// False while the device has no route; waiting downloads say so rather than fail.
    private(set) var online = true
    private(set) var hold: QueueHold?
    /// Bytes free in the save folder's volume, for rows waiting for room.
    private(set) var freeSpace: Int64?

    /// Whether the queue would take this one now: not before its start time, and only once it fits.
    func canStart(_ record: DownloadRecord) -> Bool {
        record.startAllowed(freeSpace: freeSpace)
    }

    /// Held for its start time, which the owner may skip. A download held only for room has no
    /// Start now: it would fail at once for want of space and lose the wait that starts it when
    /// it fits (PLAN, Phase 3b).
    func canStartNow(_ record: DownloadRecord) -> Bool {
        record.state == .queued && !canStart(record) && (record.startAfter ?? .distantPast) > .now
    }
    /// The last error an action hit, shown once and cleared.
    var notice: String?

    @ObservationIgnored let runner: BackgroundRunner?
    @ObservationIgnored let store: Store?
    @ObservationIgnored private var meters: [Int64: LiveMeter] = [:]
    @ObservationIgnored private var queueMeter = LiveMeter()
    @ObservationIgnored private var beat: Task<Void, Never>?
    @ObservationIgnored private let clock = ContinuousClock()
    @ObservationIgnored private let started = ContinuousClock.now

    struct PendingRemoval {
        var records: [DownloadRecord]
        var deleteFile: Bool
        /// Each unfinished download's state when removed: it is paused while hidden, so the queue
        /// cannot start it under the owner's eyes, and Undo puts it back as it was.
        var states: [Int64: DownloadRecord.State]
        var task: Task<Void, Never>
        var ids: Set<Int64> { Set(records.compactMap(\.id)) }
        var title: String { records.count == 1 ? "Removed \(records[0].displayName)" : "Removed \(records.count) downloads" }
    }

    private init() {
        do {
            let store = try Store.appGroup(Self.appGroup)
            self.store = store
            runner = BackgroundRunner(store: store, directory: URL.documentsDirectory)
        } catch {
            store = nil
            runner = nil
            failure = "Ferry could not open its list of downloads. \(error.localizedDescription)"
        }
        runner?.notifier.retry = { [weak self] in self?.retry($0) }
        runner?.notifier.pasteNewLink = { [weak self] in self?.pasteNewLink($0) }
        runner?.notifier.remove = { [weak self] id in
            guard let self else { return }
            // As the owner's remove setting says, deleting the file only when they chose that.
            remove([id], deleteFile: UserDefaults.standard.string(forKey: "removeChoice") == RemoveChoice.deleteFile.rawValue)
        }
        refresh()
        beat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self?.tick()
            }
        }
    }

    /// Which downloads are in the queue and in what state, and nothing that ticks: the queue
    /// animates when this changes, never on a speed or byte count.
    var queueShape: [String] { queue.map { "\($0.id ?? 0):\($0.state.rawValue)" } }

    // MARK: - Reading

    /// Re-reads the store. Finished is read again as deep as it is loaded, so a row removed
    /// anywhere, by Ferry or another process, leaves the list rather than lingering in memory.
    func refresh(finishedToo: Bool = true) {
        guard let store else { return }
        do {
            let hidden = pendingRemoval?.ids ?? []
            // Assigned only on change: each assignment redraws every view that reads it, and the
            // beat calls this every second.
            let unfinished = try store.unfinished().filter { !hidden.contains($0.id ?? -1) }
            if unfinished != queue { queue = unfinished }
            // Read once a beat rather than by each row it decides.
            let free = runner?.freeSpace()
            if free != freeSpace { freeSpace = free }
            if finishedToo {
                let limit = max(Self.pageSize, finished.count)
                let interval = signposter.beginInterval("firstPage")
                let page = try store.finishedPage(limit: limit)
                signposter.endInterval("firstPage", interval)
                let shown = page.filter { !hidden.contains($0.id ?? -1) }
                if shown != finished { finished = shown }
                if finishedComplete != (page.count < limit) { finishedComplete = page.count < limit }
            }
            let latest = try store.counts()
            if latest != counts { counts = latest }
        } catch {
            failure = "Ferry could not read its list of downloads. \(error.localizedDescription)"
        }
    }

    /// The next page of Finished, read along its index from the last row shown.
    func loadMoreFinished() {
        guard let store, !finishedComplete else { return }
        let interval = signposter.beginInterval("page")
        defer { signposter.endInterval("page", interval) }
        do {
            let page = try store.finishedPage(after: finished.last, limit: Self.pageSize)
            finished += page
            finishedComplete = page.count < Self.pageSize
        } catch {
            notice = "Ferry could not read older downloads. \(error.localizedDescription)"
        }
    }

    /// Months with finished downloads, newest first, for the Finished month list.
    func finishedMonths() -> [(month: Date, count: Int, bytes: Int64)] {
        (try? store?.finishedMonths()) ?? []
    }

    /// Files and bytes finished in `period`; nothing when the store cannot be read.
    func finishedTotals(in period: Range<Date>) -> (count: Int, bytes: Int64) {
        (try? store?.finishedTotals(in: period)) ?? (0, 0)
    }

    /// Loads Finished down to the start of `month`, so a jump can scroll to rows never paged in.
    func loadFinished(through month: Date) {
        guard let store, (finished.last?.finishedAt ?? .distantFuture) >= month else { return }
        do {
            finished = try store.finished(since: month)
            finishedComplete = false
            loadMoreFinished()
        } catch {
            notice = "Ferry could not read older downloads. \(error.localizedDescription)"
        }
    }

    func search(_ text: String) -> [DownloadRecord] {
        let interval = signposter.beginInterval("search")
        defer { signposter.endInterval("search", interval) }
        return shown((try? store?.search(text)) ?? [])
    }

    func downloads(matching filter: Store.Filter) -> [DownloadRecord] {
        shown((try? store?.downloads(matching: filter)) ?? [])
    }

    /// Leaves out a removal waiting out its Undo, as the lists do: in search it stayed openable,
    /// and its Resume ran a download the owner had just removed.
    private func shown(_ records: [DownloadRecord]) -> [DownloadRecord] {
        guard let hidden = pendingRemoval?.ids else { return records }
        return records.filter { !hidden.contains($0.id ?? -1) }
    }

    /// Byte ranges of a download still being fetched, from its last checkpoint; nil before the
    /// server agreed to ranges, which is also when a drop would mean starting over.
    func openRanges(_ id: Int64) -> Int? {
        guard let segments = try? store?.segments(for: id), !segments.isEmpty else { return nil }
        return segments.filter { $0.flushed < $0.end }.count
    }

    /// The same link already downloaded or in the queue, at any depth of Finished.
    func existing(link: String) -> DownloadRecord? {
        // A torrent by its info hash: two magnets for it differ in trackers and names.
        if let hash = Self.infoHash(of: link), let found = (try? store?.latest(infoHash: hash)) ?? nil {
            return shown([found]).first
        }
        return shown([(try? store?.latest(url: link)) ?? nil].compactMap { $0 }).first
    }

    static func infoHash(of link: String) -> String? {
        guard link.lowercased().hasPrefix("magnet:") else { return nil }
        return (try? TorrentSession.parse(magnet: link.trimmingCharacters(in: .whitespacesAndNewlines)))?.infoHash
    }

    /// Recorded when the link is added, so "already downloaded" finds it before it starts.
    private func recordInfoHash(_ record: DownloadRecord) {
        guard record.kind == .torrent, let id = record.id, let hash = Self.infoHash(of: record.url) else { return }
        do {
            try store?.update(id) { $0.infoHash = hash }
        } catch {
            notice = "Ferry could not save the torrent's details. \(error.localizedDescription)"
        }
    }

    /// A .torrent opened in Ferry: checked, kept by info hash, and returned as the magnet link
    /// the Add sheet takes; nil, with the reason in `notice`, when it cannot be used.
    func admitTorrent(_ file: URL) -> String? {
        guard let library = runner?.torrents?.library else {
            notice = "Ferry could not start its torrent engine, so it cannot open .torrent files now."
            return nil
        }
        // Opened in place from Files, it is readable only inside this scope.
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        do {
            return try TorrentFiles.admit(file, into: library).magnet
        } catch TorrentFiles.Refusal.tooLarge {
            notice = "That .torrent file is over 10 MB, larger than any real one; Ferry did not open it."
        } catch {
            notice = "Ferry could not read that .torrent file: \(error). Download it again, or use its magnet link."
        }
        return nil
    }

    func download(_ id: Int64) -> DownloadRecord? {
        queue.first { $0.id == id } ?? finished.first { $0.id == id } ?? (try? store?.download(id))
    }

    /// Why a queued download is not moving, or nil when it is simply next in line.
    func waitReason(for record: DownloadRecord) -> String? {
        // A download the network cut off stays active, so it waits for the route too.
        if record.state == .active { return hold?.text }
        guard record.state == .queued else { return nil }
        if let hold { return hold.text }
        if let retryAt = record.retryAt, retryAt > Date() {
            // Under a minute the wait counts down, a figure that moves; longer, a time to come back to.
            let seconds = Int(retryAt.timeIntervalSinceNow.rounded(.up))
            return seconds < 60 ? "Server not answering · trying again in \(seconds) seconds" : "Server not answering · trying again at \(Format.clock(retryAt))"
        }
        return nil
    }

    func reading(for record: DownloadRecord) -> LiveMeter.Reading {
        // A finished row never moves; not reading `readings` keeps it off the per-second redraw.
        if record.state != .completed, let id = record.id, let reading = readings[id] { return reading }
        return LiveMeter.Reading(received: record.receivedBytes, total: record.totalBytes)
    }

    func fileURL(for record: DownloadRecord) -> URL? {
        guard record.state == .completed, let name = record.fileName else { return nil }
        guard let bookmark = record.folder else { return URL.documentsDirectory.appending(path: name) }
        return SaveFolder.open(bookmark)?.appending(path: name)
    }

    /// One beat: sample the running download, then re-read, so values change together.
    private func tick() {
        let interval = signposter.beginInterval("tick")
        defer { signposter.endInterval("tick", interval) }
        let now = (clock.now - started) / .seconds(1)
        online = runner?.online ?? true
        hold = runner?.hold
        let live = runner?.liveProgress() ?? []
        var checks: [Int64: Int] = [:]
        for progress in live {
            if let checked = progress.checkedBytes, let total = progress.totalBytes, total > 0 {
                checks[progress.downloadID] = Int(checked * 100 / total)
            } else if progress.checkedBytes == nil {
                var meter = meters[progress.downloadID] ?? LiveMeter()
                meter.record(received: progress.receivedBytes, total: progress.totalBytes, at: now)
                meters[progress.downloadID] = meter
            }
        }
        checking = checks
        // Finished changes only when a download leaves the queue, so the beat re-reads it then.
        let before = Set(queue.compactMap(\.id))
        refresh(finishedToo: false)
        if Set(queue.compactMap(\.id)) != before {
            refresh()
            let finishedIDs = Set(finished.compactMap(\.id))
            arrivals += before.subtracting(Set(queue.compactMap(\.id))).intersection(finishedIDs).count
        }
        // A torrent's engine writes its bytes to the row each beat; its meter reads them there.
        for record in queue where record.kind == .torrent && record.state == .active {
            guard let id = record.id else { continue }
            var meter = meters[id] ?? LiveMeter()
            meter.record(received: record.receivedBytes, total: record.totalBytes, at: now)
            meters[id] = meter
        }
        let moving = Set(queue.filter { $0.state == .active }.compactMap(\.id))
        meters = meters.filter { moving.contains($0.key) }
        readings = meters.mapValues { $0.reading() }
        // Only what is under way or may start now: a paused, failed or later download would
        // promise a finish time the queue never reaches (PLAN: live numbers are true).
        let going = queue.filter { $0.state == .active || ($0.state == .queued && canStart($0)) }
        let received = going.reduce(Int64(0)) { $0 + max($1.receivedBytes, readings[$1.id ?? -1]?.received ?? 0) }
        let total = going.reduce(Int64(0)) { $0 + ($1.totalBytes ?? 0) }
        queueMeter.record(received: received, total: total, at: now)
        queueReading = queueMeter.reading()
    }

    // MARK: - Actions

    /// `wanted` is a torrent's chosen files in its order, nil for every file.
    /// `mediaFormat` makes it a media link: the page's video in that yt-dlp format (Phase 4b).
    func add(_ text: String, sha256: String?, fileName: String? = nil, startAfter: Date? = nil, waitsForRoom: Bool = false,
             wanted: [Bool]? = nil, share: Seeding.Goal? = nil, mediaFormat: String? = nil) throws {
        guard let store else { return }
        let checksum = sha256?.trimmingCharacters(in: .whitespacesAndNewlines)
        let record = try store.add(url: text, sha256: (checksum?.isEmpty ?? true) ? nil : checksum, fileName: fileName,
                                   startAfter: startAfter, waitsForRoom: waitsForRoom, media: mediaFormat != nil)
        recordInfoHash(record)
        // Kept before the queue starts; a run that starts first fetches the first format offered.
        if let mediaFormat, let id = record.id, let engine = runner?.engine {
            try engine.chooseMedia(id, format: mediaFormat)
        }
        if let share, record.kind == .torrent, let id = record.id {
            try store.update(id) { $0.seedGoal = share.ratio ?? DownloadRecord.notShared }
        }
        // Kept before the queue starts, so a skipped file is never begun.
        if let wanted, wanted.contains(false), let id = record.id, let torrents = runner?.torrents {
            try torrents.keepChoice(id, wanted: wanted)
        }
        refresh()
        runner?.start()
        // After the first download starts, where being told it finished makes sense (PLAN.md Phase 5).
        runner?.notifier.askOnce()
    }

    /// Adds each link through the store's gate; returns the ones it refused.
    func addAll(_ links: [String]) -> [String] {
        guard let store else { return links }
        let refused = links.filter { link in
            guard let record = try? store.add(url: link) else { return true }
            recordInfoHash(record)
            return false
        }
        refresh()
        runner?.start()
        if refused.count < links.count { runner?.notifier.askOnce() }
        return refused
    }

    func pause(_ id: Int64) {
        pause([id])
    }

    /// The files of a torrent Ferry keeps the .torrent of, every one wanted; nil for a magnet
    /// whose file list has not arrived.
    func torrentFiles(link: String) -> [TorrentFile]? {
        guard let library = runner?.torrents?.library, let hash = try? TorrentSession.parse(magnet: link).infoHash,
              let kept = TorrentFiles.kept(infoHash: hash, in: library) else { return nil }
        return try? TorrentSession.files(ofTorrent: kept.path)
    }

    /// The owner opened the file: its notification has said all it had to.
    func opened(_ id: Int64) {
        runner?.notifier.clear([id])
    }

    /// A magnet's file list from peers, for Add, kept so it is never fetched twice; nil when the
    /// torrent engine is not running, the same torrent already runs, or no one sharing it answered.
    /// `peers` hears how many have answered so far.
    func fetchTorrentFiles(link: String, peers: @escaping @Sendable (Int) -> Void) async -> [TorrentFile]? {
        guard let torrents = runner?.torrents else { return nil }
        do {
            let kept = try await torrents.fetchMetadata(magnet: link, peers: peers)
            return try TorrentSession.files(ofTorrent: kept.path)
        } catch is CancellationError {
            return nil
        } catch {
            // Add still works without the list: every file is chosen and the list comes later.
            EventLog.shared.append("torrent-metadata-failed \(error)")
            return nil
        }
    }

    /// A torrent's files with the owner's choice and, while it runs, what arrived of each.
    func torrentFiles(_ id: Int64) async -> [TorrentFile]? {
        guard let torrents = runner?.torrents, let record = download(id) else { return nil }
        if let running = await torrents.files(id) { return running }
        guard let files = torrentFiles(link: record.url) else { return nil }
        let wanted = torrents.wanted(id)
        return files.enumerated().map { index, file in
            TorrentFile(path: file.path, size: file.size, done: 0, wanted: wanted.map { index < $0.count ? $0[index] : true } ?? true)
        }
    }

    /// A running or shared torrent's trackers; nil when it is neither.
    func trackers(_ id: Int64) async -> [TrackerInfo]? {
        await runner?.torrents?.trackers(id)
    }

    /// Stops sharing a finished torrent now; it is not shared again.
    func stopSharing(_ id: Int64) {
        guard let torrents = runner?.torrents else { return }
        Task {
            await torrents.stopSharing([id])
            refresh()
        }
    }

    /// Keeps the owner's new choice of files and applies it at once to a running torrent.
    func choose(_ id: Int64, wanted: [Bool]) {
        guard let torrents = runner?.torrents else { return }
        Task {
            do {
                try await torrents.choose(id, wanted: wanted)
            } catch {
                notice = "Ferry could not change the files. \(error.localizedDescription)"
            }
            refresh()
        }
    }

    /// Only what is running or waiting pauses: a download that finished or failed between the
    /// tap and the write keeps its state rather than turning into a paused finished file.
    func pause(_ ids: [Int64]) {
        change(ids, noting: "pause") { if $0.state == .active || $0.state == .queued { $0.state = .paused } }
    }

    /// Select's Resume: paused and failed downloads go back in line, in queue order, and fill the
    /// free slots; unlike a row's Resume none takes a running download's slot, since several
    /// resumed together would otherwise push each other out. A checksum mismatch is left for its
    /// own choice, Download again or Keep anyway.
    func resume(_ ids: [Int64]) {
        change(ids, noting: "resume") {
            guard $0.state == .paused || ($0.state == .failed && !$0.checksumMismatch) else { return }
            $0.state = .queued
            $0.lastError = nil
            $0.retryAt = nil
            $0.autoRetries = 0
        }
    }

    /// Whether Select's Pause or Resume would change this download.
    static func pausable(_ record: DownloadRecord) -> Bool { record.state == .active || record.state == .queued }
    static func resumable(_ record: DownloadRecord) -> Bool {
        record.state == .paused || (record.state == .failed && !record.checksumMismatch)
    }

    func resume(_ id: Int64) {
        guard let runner else { return }
        // A torrent waits for a free slot, which web downloads take first: run now through the
        // web engine stopped a web download for it and left it marked running with no slot.
        if download(id)?.kind == .torrent {
            resume([id])
            return
        }
        Task {
            do {
                try await runner.engine.runNow(id) {
                    $0.retryAt = nil
                    $0.autoRetries = 0
                }
            } catch {
                notice = "Ferry could not resume the download. \(error.localizedDescription)"
            }
            refresh()
            runner.start()
        }
    }

    /// After a checksum mismatch: delete the unverified file and fetch every byte again.
    func downloadAgain(_ id: Int64) {
        guard let runner else { return }
        Task {
            do {
                try await runner.engine.downloadAgain(id)
            } catch {
                notice = "Ferry could not start the download again. \(error.localizedDescription)"
            }
            refresh()
            runner.start()
        }
    }

    /// A moved or expired file: the link on the clipboard replaces the old one, and the download
    /// starts over from it. Reading the clipboard asks the owner first, as iOS does for a tap.
    func pasteNewLink(_ id: Int64) {
        guard let runner, let store else { return }
        guard let link = UIPasteboard.general.url?.absoluteString ?? UIPasteboard.general.string else {
            notice = "Copy the new link first, then tap Paste a new link."
            return
        }
        Task {
            do {
                try store.replaceLink(id, with: link)
                // Drops whatever the old link left behind, partial file and ranges alike.
                try await runner.engine.downloadAgain(id)
            } catch StoreError.unsupportedURL {
                notice = "That is not a web link. Copy the file's link from your browser, then try again."
            } catch {
                notice = "Ferry could not use the new link. \(error.localizedDescription)"
            }
            refresh()
            runner.start()
        }
    }

    /// The owner keeps a file that does not match its checksum; it stays marked as not matching.
    func keepAnyway(_ id: Int64) {
        guard let runner else { return }
        Task {
            do {
                try await runner.engine.keepUnverified(id)
            } catch {
                notice = "Ferry could not keep the file. \(error.localizedDescription)"
            }
            refresh()
        }
    }

    func retry(_ id: Int64) {
        change(id) {
            $0.state = .queued
            $0.lastError = nil
            $0.retryAt = nil
            $0.autoRetries = 0
        }
    }

    /// Hides the download at once and removes it after five seconds unless Undo is tapped.
    func remove(_ id: Int64, deleteFile: Bool) {
        remove([id], deleteFile: deleteFile)
    }

    /// Several at once, as Select does; one Undo brings them all back.
    func remove(_ ids: [Int64], deleteFile: Bool) {
        runner?.notifier.clear(ids)
        commitPendingRemoval()
        let records = ids.compactMap(download)
        guard !records.isEmpty else { return }
        // Every unfinished one, not only the first running one: a second running download kept
        // fetching while hidden, and a queued one could start in the slot the first freed.
        var states: [Int64: DownloadRecord.State] = [:]
        for record in records where record.state != .completed { if let id = record.id { states[id] = record.state } }
        // Longer under VoiceOver, which needs time to reach the key it was just told of (WCAG
        // 2.2.1, timing adjustable).
        let window: Duration = UIAccessibility.isVoiceOverRunning ? .seconds(15) : .seconds(5)
        let task = Task { [weak self] in
            try? await Task.sleep(for: window)
            guard !Task.isCancelled else { return }
            self?.commitPendingRemoval()
        }
        pendingRemoval = PendingRemoval(records: records, deleteFile: deleteFile, states: states, task: task)
        // The Undo bar appears without focus; say it is there.
        AccessibilityNotification.Announcement("\(pendingRemoval?.title ?? "Removed"). Undo is available.").post()
        if !states.isEmpty { change(Array(states.keys)) { if $0.state != .completed { $0.state = .paused } } }
        refresh()
    }

    func undoRemoval() {
        guard let pending = pendingRemoval else { return }
        pending.task.cancel()
        pendingRemoval = nil
        let states = pending.states
        // An active state with no run is what the queue takes first, so a running one carries on.
        if states.isEmpty { refresh() } else { change(Array(states.keys)) { if let id = $0.id, let state = states[id] { $0.state = state } } }
    }

    private func commitPendingRemoval() {
        guard let pending = pendingRemoval, let store, let runner else { return }
        pending.task.cancel()
        pendingRemoval = nil
        var failed: [String] = []
        for record in pending.records {
            guard let id = record.id else { continue }
            do {
                try store.remove(id: id)
                runner.engine.discardPartial(id)
                runner.torrents?.discard(id)
                // The kept .torrent goes with the last download of it; until then, another
                // download of the same torrent still needs its file list.
                if let hash = record.infoHash, let torrents = runner.torrents, (try? store.latest(infoHash: hash)) == nil,
                   let kept = TorrentFiles.kept(infoHash: hash, in: torrents.library) {
                    try? FileManager.default.removeItem(at: kept)
                }
                if pending.deleteFile, record.state == .completed {
                    // A folder Ferry can no longer open (a drive unplugged, access withdrawn) kept
                    // the file with no word to the owner, who had asked for it deleted.
                    guard let url = fileURL(for: record) else {
                        failed.append("the file \(record.displayName): its folder can no longer be opened, so the file is still there.")
                        continue
                    }
                    do {
                        try FileManager.default.removeItem(at: url)
                    } catch CocoaError.fileNoSuchFile {
                        // Already deleted, in Files say: what the owner asked for is already true.
                    }
                }
            } catch {
                failed.append("\(record.displayName): \(error.localizedDescription)")
            }
        }
        // The system's own reason already ends in a full stop.
        if !failed.isEmpty { notice = "Ferry could not remove \(failed.joined(separator: " "))" }
        removals += 1
        refresh()
        // A removed file can make room for one waiting for it.
        runner.start()
    }

    /// Stops only this download if it is running, records the change before anything can start
    /// it again, and lets the queue fill the slot; the other downloads carry on.
    private func change(_ id: Int64, _ update: @escaping @Sendable (inout DownloadRecord) -> Void) {
        change([id], update)
    }

    private func change(_ ids: [Int64], noting action: String? = nil,
                        _ update: @escaping @Sendable (inout DownloadRecord) -> Void) {
        guard let runner, !ids.isEmpty else { return }
        Task {
            do {
                // Torrents first: their engine lets go of them and changes their rows in the same
                // step, since a row left active with no torrent behind it is restarted by the next
                // beat; then the rest change.
                try await runner.torrents?.halt(ids, update: update)
                try await runner.engine.halt(ids, update: update)
            } catch {
                notice = "Ferry could not change the download. \(error.localizedDescription)"
            }
            refresh()
            runner.start()
            guard let action else { return }
            // What the rows became, then and 3 s on: a Resume all that came back paused on the
            // phone left nothing in the log to say which rows or why (owner, 2026-11-30).
            runner.note("\(action) n=\(ids.count) \(states(of: ids))")
            try? await Task.sleep(for: .seconds(3))
            runner.note("\(action)-after-3s \(states(of: ids))")
        }
    }

    /// The states of these downloads as counts, such as `queued=2 paused=1`, for the event log.
    private func states(of ids: [Int64]) -> String {
        let wanted = Set(ids)
        let counts = Dictionary(grouping: queue.filter { $0.id.map(wanted.contains) ?? false }, by: \.state.rawValue)
        return counts.keys.sorted().map { "\($0)=\(counts[$0]!.count)" }.joined(separator: " ")
    }

    /// Cellular or Low Power Mode changed in Settings: hold or release the queue now.
    func queueRulesChanged() {
        guard let runner else { return }
        Task {
            await runner.reevaluate()
            refresh()
            runner.start()
        }
    }

    /// A raised limit starts waiting downloads at once; a lowered one lets running ones finish.
    func downloadsAtOnceChanged() {
        guard let runner else { return }
        runner.start()
    }
}
