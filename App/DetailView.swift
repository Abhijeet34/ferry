import FerryKit
import FerryTorrent
import QuickLook
import SwiftUI

/// One download. The large figure appears only while progress is the job; a finished file
/// leads with Open, and a fault is said in words with the way out.
struct DetailView: View {
    let id: Int64
    let model: AppModel
    @State private var preview: URL?
    @State private var confirmingKeep = false
    @State private var showsFolder = false
    /// A torrent's files once its list is known, for the Files row and its chooser.
    @State private var torrentFiles: [TorrentFile]?
    @State private var choosingFiles = false
    @State private var trackers: [TrackerInfo]?
    @AppStorage("removeChoice") private var removeChoice = RemoveChoice.ask
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var size

    /// The folder this download's file was saved in, for Saved in.
    private var savedFolder: URL {
        model.download(id)?.folder.flatMap(SaveFolder.open) ?? .documentsDirectory
    }

    var body: some View {
        Group {
            if let record = model.download(id) {
                content(record)
            } else {
                ContentUnavailableView("Removed", systemImage: "trash", description: Text("This download is no longer in Ferry."))
            }
        }
        .background(Palette.ground)
        .navigationBarTitleDisplayMode(.inline)
        // A pushed screen has its own bottom bar; Harbour hides the tabs under it.
        .toolbar(.hidden, for: .tabBar)
        .quickLookPreview($preview)
        .ferryFolder(savedFolder, isPresented: $showsFolder)
        .onChange(of: model.pendingRemoval?.ids) { _, removing in
            if removing?.contains(id) == true { dismiss() }
        }
        // Again as it runs: a magnet's list arrives from peers, and each file's progress moves.
        .task(id: model.download(id)?.receivedBytes) {
            guard model.download(id)?.kind == .torrent else { return }
            torrentFiles = await model.torrentFiles(id)
            trackers = await model.trackers(id)
        }
        .sheet(isPresented: $choosingFiles) {
            if let files = torrentFiles {
                FileChooser(files: files) { wanted in model.choose(id, wanted: wanted) }
            }
        }
    }

    private func content(_ record: DownloadRecord) -> some View {
        let reading = model.reading(for: record)
        return List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.displayName)
                        .font(.legible(.title2, weight: .bold))
                        .foregroundStyle(Palette.ink)
                    Text([record.host, record.totalBytes.map(Format.bytes)].compactMap { $0 }.joined(separator: " · "))
                        .font(.legible(.subheadline))
                        .foregroundStyle(Palette.slate)
                }
                head(record, reading)
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))

            Section {
                details(record)
            } header: {
                Text("Details").sectionHeading()
            }
            .card()
        }
        .listStyle(.insetGrouped)
        // The name sits right under the back button, as Harbour draws it, not a section's gap below.
        .contentMargins(.top, 0, for: .scrollContent)
        .listSectionSpacing(.compact)
        .factList()
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom) { actions(record) }
        .toolbar {
            if record.state != .completed, let url = URL(string: record.url) {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: url) { Label("Share link", systemImage: "square.and.arrow.up") }
                }
            }
            if record.state == .failed, record.checksumMismatch {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("More", systemImage: "ellipsis") {
                        Button("Keep anyway…", systemImage: "exclamationmark.triangle") { confirmingKeep = true }
                    }
                }
            }
        }
        .confirmSheet(
            "Keep a file that does not match?",
            isPresented: $confirmingKeep,
            message: "Ferry cannot tell whether it was damaged or changed. It moves to your downloads folder and stays marked as not matching.",
            choices: [ConfirmChoice(title: "Keep anyway", role: .destructive) { model.keepAnyway(id) }]
        )
    }

    @ViewBuilder private func head(_ record: DownloadRecord, _ reading: LiveMeter.Reading) -> some View {
        switch record.state {
        case .completed:
            if record.checksumMismatch {
                // Kept anyway: never shown as verified.
                Label("Kept \(record.finishedAt.map { Format.day($0) } ?? "") · does not match its checksum", systemImage: "exclamationmark.triangle")
                    .font(.legible(.subheadline))
                    .foregroundStyle(Palette.fault)
            } else {
                let arrived = "Arrived \(record.finishedAt.map { Format.day($0) } ?? "")\(record.sha256 != nil ? " · checksum matches" : "")"
                // The check's own description is "Selected", which would read as a selection state. In a
                // List row accessibilityHidden on the icon is dropped (measured 2026-11-18), so the
                // whole line is represented by its words alone.
                Label(arrived, systemImage: "checkmark.circle.fill")
                    .labelStyle(TightLabel())
                    .accessibilityRepresentation { Text(arrived) }
                    .font(.legible(.subheadline))
                    .foregroundStyle(Palette.ok)
            }
            if let url = model.fileURL(for: record) {
                HStack(spacing: 10) {
                    Button {
                        preview = url
                        model.opened(id)
                    } label: { Text("Open").frame(maxWidth: .infinity) }
                        .buttonStyle(.primary)
                    ShareLink(item: url) { RoundKey(systemImage: "square.and.arrow.up") }
                        .roundKeyStyle()
                        .accessibilityLabel("Share")
                }
                .padding(.top, 10)
            }
        case .failed:
            let fault = Fault(record.lastError)
            FaultText(headline: fault.headline, detail: fault.detail,
                      action: fault.pasteNewLink ? ("Paste a new link", { model.pasteNewLink(id) }) : nil)
                .padding(.top, 10)
        case .active where model.checking[id] != nil:
            // Bytes are all here; the file stays private until the hash matches.
            Label("Checking the file · \(model.checking[id] ?? 0)%", systemImage: "checkmark.shield")
                .font(.legible(.headline, weight: .semibold))
                .foregroundStyle(Palette.ink)
                .monospacedDigit()
                .contentTransition(.identity)
                .padding(.top, 14)
            FerryLine(fraction: Double(model.checking[id] ?? 0) / 100, color: Palette.ok, height: 24)
            Text("The file opens once it matches. Until then it stays inside Ferry.")
                .font(.legible(.subheadline))
                .foregroundStyle(Palette.slate)
        case .active, .queued, .paused:
            Figure(value: reading.percent.map(String.init) ?? "–", unit: "%")
                .padding(.top, 14)
            if let total = reading.total, total > 0 {
                FerryLine(fraction: Double(reading.received) / Double(total), speed: record.state == .active ? reading.bytesPerSecond : nil, height: 24)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(progressLine(record, reading))
                if record.state == .active, let minutes = reading.minutesLeft, let seconds = reading.secondsLeft {
                    Text("\(Format.minutes(minutes)) left · finishes \(Format.clock(Date().addingTimeInterval(seconds)))")
                }
            }
            .font(.legible(.subheadline))
            .foregroundStyle(Palette.slate)
            .monospacedDigit()
            .contentTransition(.identity)
        }
    }

    private func progressLine(_ record: DownloadRecord, _ reading: LiveMeter.Reading) -> String {
        let of = reading.total.map { " of \(Format.bytes($0))" } ?? ""
        switch record.state {
        case .active where !model.online:
            return "\(Format.bytes(reading.received))\(of) · \(model.waitReason(for: record) ?? "")"
        case .active:
            let speed = reading.bytesPerSecond.map { " at \(Format.rate($0))" } ?? ""
            return "\(Format.bytes(reading.received))\(of)\(speed)"
        case .paused: return "\(Format.bytes(reading.received))\(of) · paused"
        case .queued where model.waitReason(for: record) == nil && !model.canStart(record):
            // The owner's Start choice, as its row says it.
            if let after = record.startAfter, after > .now {
                return "\(Format.bytes(reading.received))\(of) · starts after \(after.timeIntervalSinceNow < 86_400 ? Format.clock(after) : Format.day(after))"
            }
            return "\(Format.bytes(reading.received))\(of) · waiting for room"
        default: return "\(Format.bytes(reading.received))\(of) · \(model.waitReason(for: record) ?? "waiting")"
        }
    }

    @ViewBuilder private func details(_ record: DownloadRecord) -> some View {
        if record.state == .completed {
            LabeledContent("Saved in") {
                Button { showsFolder = true } label: {
                    Label(SaveFolder.name(of: record.folder), systemImage: "folder")
                        .labelStyle(TrailingIcon())
                }
                .accessibilityHint("Shows the folder")
            }
            if record.folderMissed {
                Text("Your folder could not be reached when this finished, so it is in Ferry's folder.")
                    .font(.legible(.footnote))
                    .foregroundStyle(Palette.slate)
            }
            // Time spent fetching, without pauses or a scheduled wait, by Ferry or by iOS while
            // Ferry was closed; the speed is the average over that time. Files from before it was
            // counted have none and show nothing rather than a guess.
            if record.activeSeconds > 0, let total = record.totalBytes {
                let seconds = max(0.1, record.activeSeconds)
                // Short enough to sit beside its label at the default size: "under a second ·
                // 1.3 MB/s average" was cut to "under a sec…B/s average" (2026-11-19).
                LabeledContent("Download time", value: "\(seconds < 1 ? "under 1 s" : Format.duration(seconds)) at \(Format.speed(Double(total) / seconds))")
            }
        }
        if record.state == .failed {
            if let reply = record.serverReply ?? Fault.reply(record.lastError) {
                LabeledContent("From the server", value: reply)
            }
            if let hashes = Fault.hashes(record.lastError) {
                // Short forms, as Harbour shows them: enough to compare by eye with the site's.
                LabeledContent("Expected") { Text(Fault.short(hashes.expected)).monospaced() }
                    .accessibilityValue(hashes.expected)
                LabeledContent("This file") { Text(Fault.short(hashes.actual)).monospaced() }
                    .accessibilityValue(hashes.actual)
            }
        }
        let running = [.active, .queued, .paused].contains(record.state)
        if running {
            // Harbour's downloading facts: how it is fetched and whether a drop costs anything.
            // One store read per redraw; the screen redraws every second.
            let ranges = model.openRanges(id)
            if record.state == .active, model.online, let open = ranges, open > 0 {
                LabeledContent("Connections", value: "\(open)")
            }
            if let host = record.host { LabeledContent("From", value: host) }
            if record.kind == .torrent {
                torrentFacts(record)
                if let goal = record.seedGoal {
                    LabeledContent("After downloading", value: goal < 0 ? "Not shared"
                        : (Seeding.Goal.allCases.first { $0.ratio == goal }?.title ?? "Shared"))
                }
            }
            if ranges != nil {
                LabeledContent("Resumes if the connection drops") {
                    Label("Yes", systemImage: "checkmark").labelStyle(TightLabel()).foregroundStyle(Palette.ok)
                }
            }
        } else {
            LabeledContent("Link") {
                Text(record.url.replacing(/^https?:\/\//, with: "")).lineLimit(1).truncationMode(.middle)
            }
        }
        if record.kind == .torrent, record.state == .completed { sharingFacts(record) }
        if let sha = record.sha256, record.state != .failed {
            LabeledContent("Checksum") { Text(sha).lineLimit(1).truncationMode(.middle).monospaced() }
        }
        let mismatch = record.checksumMismatch
        if record.state == .failed, !mismatch {
            let last = record.updatedAt
            LabeledContent("Tried", value: record.attempts == 1 ? "once, \(Format.day(last))" : "\(record.attempts) times, last \(Format.day(last))")
        }
        // A mismatch's facts are the two hashes and the link; when it was added does not help.
        if record.state != .completed, !(record.state == .failed && mismatch) {
            LabeledContent("Added", value: Format.day(record.createdAt))
        }
    }

    /// A finished torrent: whether it is still shared, until when, and a way to stop.
    @ViewBuilder
    private func sharingFacts(_ record: DownloadRecord) -> some View {
        if let goal = record.seedGoal {
            let until = goal > 0 ? record.totalBytes.map { "until \(Format.bytes(Int64(goal * Double($0)))) sent" } : nil
            LabeledContent("Sharing", value: until ?? "until you stop it")
            LabeledContent("Sent to others", value: Format.bytes(record.uploadedBytes))
            if record.peers > 0 { LabeledContent("Peers", value: "\(record.peers)") }
            trackersRow
            Button("Stop sharing", role: .destructive) { model.stopSharing(id) }
        } else if record.uploadedBytes > 0 {
            LabeledContent("Sent to others", value: Format.bytes(record.uploadedBytes))
        }
    }

    /// How many trackers answer, opening the list of them; absent with none, as for a bare magnet.
    @ViewBuilder
    private var trackersRow: some View {
        if let trackers, !trackers.isEmpty {
            NavigationLink {
                TrackersView(id: id, model: model)
            } label: {
                LabeledContent("Trackers", value: "\(trackers.filter { $0.state == .answered }.count) of \(trackers.count) answering")
                    .monospacedDigit()
            }
        }
    }

    /// Harbour's torrent facts: who it comes from, what it gave back, and which files.
    @ViewBuilder
    private func torrentFacts(_ record: DownloadRecord) -> some View {
        if record.state == .active { LabeledContent("Peers", value: "\(record.peers)") }
        if record.uploadedBytes > 0 { LabeledContent("Sent to others", value: Format.bytes(record.uploadedBytes)) }
        trackersRow
        if let files = torrentFiles, files.count > 1 {
            Button {
                choosingFiles = true
            } label: {
                LabeledContent("Files") {
                    HStack(spacing: 6) {
                        Text("\(files.filter(\.wanted).count) of \(files.count) chosen").monospacedDigit()
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).accessibilityHidden(true)
                    }
                }
            }
            .foregroundStyle(Palette.ink)
            .accessibilityHint("Choose which files to download")
        }
    }

    private func actions(_ record: DownloadRecord) -> some View {
        // Side by side, the words break at accessibility sizes; stacked, each stays whole.
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            if let id = record.id {
                switch record.state {
                case .active where model.checking[id] != nil:
                    primary("Pause") { model.pause(id) }
                case .queued where model.canStartNow(record):
                    primary("Start now") { model.resume(id) }
                case .active, .queued:
                    primary("Pause") { model.pause(id) }
                case .paused:
                    primary("Resume") { model.resume(id) }
                case .failed where record.checksumMismatch:
                    primary("Download again") { model.downloadAgain(id) }
                case .failed:
                    primary("Retry") { model.retry(id) }
                case .completed:
                    EmptyView()
                }
            }
            // Words only, at equal widths, as every bottom bar in Harbour.
            Button(role: .destructive) { askToRemove(record) } label: {
                Text("Remove").frame(maxWidth: .infinity)
            }
            .buttonStyle(.tonal)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
        .bottomBarBacking()
    }

    private func primary(_ title: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) { Text(title).frame(maxWidth: .infinity) }
            .buttonStyle(.primary)
    }

    private func askToRemove(_ record: DownloadRecord) {
        switch removeChoice {
        case .ask: model.confirmingRemoval = record
        case .keepFile: model.remove(id, deleteFile: false)
        case .deleteFile: model.remove(id, deleteFile: true)
        }
    }
}

/// "Ferry ↗": the arrow after the words, since it leaves Ferry for Files.
struct TrailingIcon: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.title
            configuration.icon.imageScale(.small)
        }
    }
}

/// Finished, newest first, by day; older pages load along the index as the list nears its end.
/// One fold of Finished, such as Yesterday or Older, as its own list (Harbour frame 26): days
/// grouped, the month bar with its files and size, Select, and paging along the index.
struct FinishedHistory: View {
    let title: String
    let period: Range<Date>
    let model: AppModel
    /// Rows on screen now. Not view state: rows cross the bar many times a second while
    /// scrolling, and only a change of month needs Finished drawn again.
    @State private var visible = VisibleRows()
    /// The month of the newest row on screen, which is the topmost one in this newest-first list.
    @State private var shownMonth: Date?
    @State private var months: [(month: Date, count: Int, bytes: Int64)] = []
    @State private var selecting = false
    @State private var picks: Set<Int64?> = []
    /// The month bar's bottom edge on screen; a row above it is drawn but covered.
    @State private var barBottom: CGFloat = 0

    /// The loaded rows in this fold; rows load newest first, so newer ones are paged past.
    private var rows: [DownloadRecord] {
        model.finished.filter { period.contains($0.finishedAt ?? $0.updatedAt) }
    }

    var body: some View {
        ScrollViewReader { proxy in
            list
                .safeAreaInset(edge: .top, spacing: 0) {
                    if months.count > 1, let month = shownMonth ?? rows.first.flatMap(Self.month) {
                        monthMenu(current: month, proxy: proxy)
                            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { barBottom = $0 }
                    }
                }
        }
        .task(id: "\(model.finished.count) \(model.removals)") {
            // Months this fold reaches into, including the one it starts partway through.
            let first = Self.month(period.lowerBound) ?? period.lowerBound
            months = model.finishedMonths().filter { $0.month >= first && $0.month < period.upperBound }
            // Newer rows come first in the pages, so read on until this fold's rows arrive.
            if rows.isEmpty, !model.finishedComplete { model.loadMoreFinished() }
        }
        .finishedSelection(rows: rows, model: model, selecting: $selecting, picks: $picks)
        // A pushed list keeps the tabs out of the way, as Show all does; Select's bar takes the edge.
        .toolbar(.hidden, for: .tabBar)
    }

    private static func month(of record: DownloadRecord) -> Date? {
        record.finishedAt.flatMap(month)
    }

    private static func month(_ date: Date) -> Date? {
        Calendar.current.dateInterval(of: .month, for: date)?.start
    }

    private func rowShown(_ record: DownloadRecord, _ shown: Bool) {
        guard let id = record.id else { return }
        if shown { visible.dates[id] = record.finishedAt } else { visible.dates.removeValue(forKey: id) }
        let newest = visible.dates.values.compactMap { $0 }.max()
        let month = newest.flatMap(Self.month)
        if month != shownMonth { shownMonth = month }
    }

    /// Names where the list is; its system menu jumps to any month, loading older rows first.
    private func monthMenu(current: Date, proxy: ScrollViewProxy) -> some View {
        Menu {
            ForEach(months, id: \.month) { entry in
                Button("\(entry.month.formatted(.dateTime.month(.wide).year())) · \(entry.count)") {
                    jump(to: entry.month, proxy: proxy)
                }
            }
        } label: {
            Label(current.formatted(.dateTime.month(.wide).year()), systemImage: "chevron.up.chevron.down")
                .labelStyle(TrailingIcon())
                .font(.legible(.subheadline, weight: .semibold))
                .foregroundStyle(Palette.ink)
                .frame(minHeight: 44)
        }
        .accessibilityLabel("Month, \(current.formatted(.dateTime.month(.wide).year()))")
        .accessibilityHint("Jumps to another month")
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .trailing) {
            if let entry = months.first(where: { $0.month == current }) {
                Text(Summary.text(count: entry.count, bytes: entry.bytes))
                    .font(.legible(.subheadline))
                    .foregroundStyle(Palette.slate)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 20)
        .background(Palette.ground)
    }

    private func jump(to month: Date, proxy: ScrollViewProxy) {
        model.loadFinished(through: month)
        let end = Calendar.current.date(byAdding: .month, value: 1, to: month) ?? month
        guard let target = rows.first(where: { ($0.finishedAt ?? .distantPast) < end })?.id else { return }
        // The rows just loaded are laid out on the next pass; scroll once they exist.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            // A List scrolls by its ForEach identity, which is the record's optional id. It scrolls
            // only to rows and treats a fractional anchor as the centre (both measured 2026-11-18),
            // so the day's header sits just above, under the month bar.
            proxy.scrollTo(Optional(target), anchor: .top)
        }
    }

    private var list: some View {
        SelectableList {
            ForEach(days, id: \.title) { day in
                Section {
                    ForEach(day.rows) { record in
                        DownloadRow(record: record, model: model)
                            // onScrollVisibilityChange does not fire for List rows, and onAppear also fires
                            // for rows scrolled under the month bar, so a row counts once its bottom clears it.
                            .onGeometryChange(for: Bool.self) { [barBottom] in $0.frame(in: .global).maxY > barBottom } action: { shown in
                                rowShown(record, shown)
                            }
                            .onAppear {
                                if record.id == rows.last?.id { model.loadMoreFinished() }
                            }
                            .onDisappear { rowShown(record, false) }
                    }
                } header: {
                    SectionHeader(title: day.title, count: Summary.count(day.rows))
                }
                .card()
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Palette.ground)
        .overlay {
            if rows.isEmpty, model.finishedComplete {
                ContentUnavailableView("Nothing here now", systemImage: "checkmark.circle", description: Text("These downloads were removed."))
            }
        }
        .navigationTitle(title)
        // In the bar: the month bar below is this list's heading, and a large title under it
        // was covered by the bar (2026-11-19).
        .navigationBarTitleDisplayMode(.inline)
    }

    private var days: [(title: String, rows: [DownloadRecord])] {
        let interval = signposter.beginInterval("days")
        defer { signposter.endInterval("days", interval) }
        let calendar = Calendar.current
        var groups: [(title: String, rows: [DownloadRecord])] = []
        var groupDay: Date?
        for record in rows {
            let date = record.finishedAt ?? record.updatedAt
            // Rows are newest first, so a day's rows are adjacent: name a day once, not each row.
            if let day = groupDay, calendar.isDate(date, inSameDayAs: day) {
                groups[groups.count - 1].rows.append(record)
                continue
            }
            let title: String
            if calendar.isDateInToday(date) { title = "Today" }
            else if calendar.isDateInYesterday(date) { title = "Yesterday" }
            else { title = date.formatted(.dateTime.day().month(.wide).year()) }
            groupDay = date
            groups.append((title, [record]))
        }
        return groups
    }
}

/// Which finished rows are on screen and when each finished; a reference, so a change to it
/// does not draw Finished again.
final class VisibleRows {
    var dates: [Int64: Date?] = [:]
}
