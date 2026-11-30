import FerryKit
import SwiftUI

struct QueueView: View {
    let model: AppModel
    @Binding var adding: Bool
    @Binding var settings: Bool
    /// Owned by the root, which hides the tab bar while the selection bar takes its edge.
    @Binding var selecting: Bool
    var showFinished: () -> Void = {}
    @State private var picks: Set<Int64?> = []
    @State private var confirmingRemove = false
    @AppStorage("removeChoice") private var removeChoice = RemoveChoice.ask

    private var attention: [DownloadRecord] { model.queue.filter { $0.state == .failed } }
    private var downloading: [DownloadRecord] { model.queue.filter { $0.state == .active } }
    private var upNext: [DownloadRecord] { model.queue.filter { $0.state == .queued || $0.state == .paused } }

    var body: some View {
        SelectableList {
            // While something moves, waits or is paused; a queue of faults has no progress to show.
            if model.queue.contains(where: { $0.state == .active || $0.state == .queued || $0.state == .paused }) {
                Section {
                    QueueHeader(model: model)
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
            }

            ShortSection(title: "Needs attention", rows: attention, model: model, attention: true)
            ShortSection(title: "Downloading", rows: downloading, model: model, limit: .max)
            ShortSection(title: "Up next", rows: upNext, model: model, counted: true)
        }
        .environment(\.downloadPicks, selecting ? $picks : nil)
        .listStyle(.insetGrouped)
        // A download changing state moves to its new section rather than blinking there.
        .motion(Motion.state, value: model.queueShape)
        .scrollContentBackground(.hidden)
        .background(Palette.ground)
        .overlay {
            if model.queue.isEmpty {
                // Finished is newest first, so today's rows are a prefix.
                let today = Array(model.finished.prefix { $0.finishedAt.map(Calendar.current.isDateInToday) ?? false })
                if today.isEmpty { FirstRun(adding: $adding) } else { AllDone(today: today, showFinished: showFinished) }
            }
        }
        .navigationTitle("Queue")
        .toolbar {
            if selecting {
                ToolbarItem(placement: .topBarLeading) {
                    let all = picked.count == model.queue.count
                    Button(all ? "Deselect all" : "Select all") { picks = all ? [] : Set(model.queue.map(\.id)) }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { endSelecting() }
                }
            } else {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Settings", systemImage: "gearshape") { settings = true }
                }
                if !model.queue.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Select") { selecting = true }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Add", systemImage: "plus") { adding = true }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if selecting { selectionBar }
        }
        // The last download finished or was removed elsewhere: nothing is left to pick.
        .onChange(of: model.queue.isEmpty) { _, empty in if empty { endSelecting() } }
        .confirmSheet(
            picked.count == 1 ? "Remove 1 download?" : "Remove \(picked.count) downloads?",
            isPresented: $confirmingRemove,
            message: "What has arrived so far is deleted. You can undo for a few seconds.",
            choices: [ConfirmChoice(title: picked.count == 1 ? "Remove download" : "Remove downloads", role: .destructive) { removePicks() }]
        )
    }

    /// The picks still in the queue: one that finished or was removed while picking drops out.
    private var picked: [DownloadRecord] { model.queue.filter { picks.contains($0.id) } }

    private func endSelecting() {
        selecting = false
        picks = []
    }

    /// Pause and Resume for what is picked, each acting only on the picks it can change, then
    /// the count, then Remove. Picking stays on after Pause or Resume, so the other key undoes it.
    private var selectionBar: some View {
        let picked = picked
        let pausable = picked.filter(AppModel.pausable).compactMap(\.id)
        let resumable = picked.filter(AppModel.resumable).compactMap(\.id)
        return HStack(spacing: 10) {
            Button { model.pause(pausable) } label: { RoundKey(systemImage: "pause.fill") }
                .roundKeyStyle()
                .accessibilityLabel("Pause \(pausable.count)")
                .disabled(pausable.isEmpty)
            Button { model.resume(resumable) } label: { RoundKey(systemImage: "play.fill") }
                .roundKeyStyle()
                .accessibilityLabel("Resume \(resumable.count)")
                .disabled(resumable.isEmpty)
            Text(picked.isEmpty ? "Select downloads" : Summary.count(picked))
                .font(.legible(.subheadline))
                .foregroundStyle(Palette.slate)
                .monospacedDigit()
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            Button(role: .destructive) {
                // An unfinished download has no file to keep, so Keep and Delete both just remove;
                // only Ask asks, and Undo covers the rest.
                if removeChoice == .ask { confirmingRemove = true } else { removePicks() }
            } label: {
                RoundKey(systemImage: "trash", color: Palette.fault)
            }
            .roundKeyStyle()
            .accessibilityLabel("Remove \(picked.count)")
            .disabled(picked.isEmpty)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
        .bottomBarBacking()
    }

    private func removePicks() {
        model.remove(picked.compactMap(\.id), deleteFile: true)
        endSelecting()
    }
}

/// The full-width ferry line for the whole queue, and the rate in ink in the line beneath.
private struct QueueHeader: View {
    let model: AppModel
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let reading = model.queueReading
        let waiting = model.queue.filter { $0.state == .queued || $0.state == .paused }.count
        let pausable = model.queue.filter(AppModel.pausable).compactMap(\.id)
        let paused = model.queue.filter { $0.state == .paused }.compactMap(\.id)
        // At accessibility sizes the key goes beneath the line: beside it, the key's fixed width
        // left the rate one letter wide and pushed every row off the screen (iPhone 17, 2026-11-30).
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                             : AnyLayout(HStackLayout(alignment: .center, spacing: 8))
        layout {
            VStack(alignment: .leading, spacing: 8) {
                if !pausable.isEmpty {
                    FerryLine(fraction: reading.total.map { $0 > 0 ? Double(reading.received) / Double($0) : 0 } ?? 0, speed: reading.bytesPerSecond)
                }
                // One Text, so at large sizes it wraps as a sentence instead of splitting into columns.
                (pausable.isEmpty ? Text(paused.count == 1 ? "1 download paused" : "\(paused.count) downloads paused") : rateLine(reading, waiting: waiting))
                    .font(.legible(.subheadline))
                    .foregroundStyle(Palette.slate)
                    .monospacedDigit()
                    .contentTransition(.identity)
            }
            .accessibilityElement(children: .combine)
            // Fills the width in every state, so the key keeps one place: without the ferry line
            // the text shrank to its words and pulled the key in beside them (iPhone 17, 2026-11-30).
            .frame(maxWidth: .infinity, alignment: .leading)
            // The whole queue in one tap, at the end of the line that speaks for the whole queue:
            // Select takes three taps for what is most often all of it, and stays for a few.
            // Named in words: a bare play or pause icon read as the queue's state as easily as
            // the key's action, beside rows that each show their own (owner, 2026-11-30).
            if !pausable.isEmpty {
                queueKey("Pause all", icon: "pause.fill", stacked: stacked) { model.pause(pausable) }
            } else if !paused.isEmpty {
                queueKey("Resume all", icon: "play.fill", stacked: stacked) { model.resume(paused) }
            }
        }
    }

    private func queueKey(_ title: String, icon: String, stacked: Bool, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Label(title, systemImage: icon)
                .font(.legible(.subheadline, weight: .semibold))
                .foregroundStyle(Palette.ink)
                .labelStyle(.titleAndIcon)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .contentShape(Capsule())
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("queue \(title)")
        // The capsule's inset hangs outside, so its text lines up with the edge it sits against.
        .padding(stacked ? .leading : .trailing, -12)
    }

    private func rateLine(_ reading: LiveMeter.Reading, waiting: Int) -> Text {
        // Each part only when it says something: no "0 up next" beside the last download.
        var parts: [String] = []
        // Says why the queue is slower than the connection, so a limit is never a mystery.
        if let limit = SpeedLimit.value { parts.append("limit \(Format.speed(Double(limit)))") }
        // Nothing can start yet: say what the queue waits for, not "1 up next" beside an
        // empty line, as if something were about to begin.
        let idle = !model.queue.contains { $0.state == .active || ($0.state == .queued && model.canStart($0)) }
        let later = model.queue.compactMap { $0.state == .queued ? $0.startAfter : nil }.filter { $0 > .now }.min()
        let room = model.queue.filter { $0.state == .queued && $0.waitsForRoom && !model.canStart($0) }.count
        if idle, later != nil || room > 0 {
            if let later { parts.append("next starts after \(Format.clock(later))") }
            if room > 0 { parts.append("\(room) waiting for room") }
        } else if waiting > 0 {
            parts.append("\(waiting) up next")
        }
        if let seconds = reading.secondsLeft, model.queue.allSatisfy({ $0.totalBytes != nil }) {
            parts.append("queue finishes about \(Format.clock(Date().addingTimeInterval(seconds)))")
        }
        let rest = parts.joined(separator: " · ")
        guard let speed = reading.bytesPerSecond, speed > 0 else { return Text(rest) }
        let rate = Text(Format.rate(speed)).font(.legible(.subheadline, weight: .semibold)).foregroundStyle(Palette.ink)
        return rest.isEmpty ? rate : Text("\(rate) · \(rest)")
    }
}

/// Title on the left, count on the right; stacked at accessibility sizes so neither word breaks.
struct SectionHeader: View {
    let title: String
    let count: String
    var color: Color = Palette.slate
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout())
        layout {
            Text(title).foregroundStyle(color)
            if !size.isAccessibilitySize { Spacer() }
            Text(count).foregroundStyle(Palette.slate).fontWeight(.regular)
        }
        .font(.legible(.subheadline, weight: .semibold))
        .textCase(nil)
    }
}

/// Long sections shorten one way only: two rows, then Show all, when there are more than three.
struct ShortSection: View {
    let title: String
    let rows: [DownloadRecord]
    let model: AppModel
    var attention = false
    var limit = 3
    /// Harbour counts only the section that waits: "Up next 4 files, 4.9 GB".
    var counted = false

    @Environment(\.downloadPicks) private var picks

    var body: some View {
        if !rows.isEmpty {
            // While picking every row shows, so what Select all picks is on screen to see.
            let short = picks == nil && rows.count > limit
            Section {
                let shown = short ? Array(rows.prefix(2)) : rows
                ForEach(shown) { record in
                    DownloadRow(record: record, model: model)
                }
                if short {
                    NavigationLink {
                        SectionList(title: title, rows: rows, model: model)
                            .environment(\.listIsPushed, true)
                    } label: {
                        Text("Show all \(rows.count)")
                            .font(.legible(.subheadline, weight: .medium))
                            .foregroundStyle(Palette.tint)
                    }
                }
            } header: {
                SectionHeader(title: title, count: counted ? Summary.count(rows) : "", color: attention ? Palette.fault : Palette.slate)
            }
            .card()
        }
    }
}

struct SectionList: View {
    let title: String
    let rows: [DownloadRecord]
    let model: AppModel

    var body: some View {
        SelectableList {
            Section {
                ForEach(rows) { DownloadRow(record: $0, model: model) }
            } header: {
                Text(Summary.count(rows)).textCase(nil)
            }
            .card()
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Palette.ground)
        .navigationTitle(title)
        // The one action that applies to the whole section, as Harbour's wide tonal key.
        .safeAreaInset(edge: .bottom) {
            // A checksum mismatch is left out: retrying re-checks the same bytes (Fault.swift), and
            // its way out is Download again or Keep anyway.
            let retryable = rows.filter { !$0.checksumMismatch }
            if rows.allSatisfy({ $0.state == .failed }), !retryable.isEmpty {
                Button { model.resume(retryable.compactMap(\.id)) } label: {
                    Text("Retry all \(retryable.count)").frame(maxWidth: .infinity)
                }
                .buttonStyle(.tonal)
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
                .bottomBarBacking()
            }
        }
        .toolbar(.hidden, for: .tabBar)
    }
}

/// Counts that say their unit: "4 files, 4.9 GB".
enum Summary {
    static func bytes(_ rows: [DownloadRecord]) -> Int64 {
        rows.reduce(0) { $0 + ($1.totalBytes ?? 0) }
    }

    /// The size only when every row's size is known: a sum of the known ones understated the
    /// section ("3 files, 6.2 GB" with 7 GB waiting, design review 2026-11-19).
    static func count(_ rows: [DownloadRecord]) -> String {
        text(count: rows.count, bytes: rows.allSatisfy { $0.totalBytes != nil } ? bytes(rows) : 0)
    }

    /// "4 files, 4.9 GB": every count names its unit (PLAN, Phase 2).
    static func text(count: Int, bytes: Int64) -> String {
        let files = count == 1 ? "1 file" : "\(count) files"
        return bytes > 0 ? "\(files), \(Format.bytes(bytes))" : files
    }
}

/// One download in a list. The whole row opens the detail; the trailing button acts in place.
struct DownloadRow: View {
    let record: DownloadRecord
    let model: AppModel
    @AppStorage("removeChoice") private var removeChoice = RemoveChoice.ask
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.downloadSelection) private var selection
    @Environment(\.downloadPicks) private var picks
    @Environment(\.searchMatch) private var match
    @Environment(\.listIsPushed) private var pushed
    @Environment(\.horizontalSizeClass) private var width

    /// In search results the match is in ink and the rest of the name in slate, so the eye lands
    /// on why the row is there; elsewhere the whole name is ink.
    private func highlighted(_ name: String) -> AttributedString {
        guard !match.isEmpty else { return AttributedString(name) }
        var text = AttributedString(name)
        guard let range = text.range(of: match, options: [.caseInsensitive, .diacriticInsensitive]) else { return text }
        text.foregroundColor = Palette.slate
        text[range].foregroundColor = Palette.ink
        text[range].font = .legible(.body, weight: .semibold)
        return text
    }

    var body: some View {
        // While picking, a tap ticks the row; a link's chevron would promise a detail it does not open.
        Group {
            if let picks {
                // The row draws its own tick: List's edit mode would also bring the TabView's search
                // field onto Finished (iOS 27.2, measured 2026-11-18).
                let picked = picks.wrappedValue.contains(record.id)
                Button {
                    if picked { picks.wrappedValue.remove(record.id) } else { picks.wrappedValue.insert(record.id) }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 22))
                            .foregroundStyle(picked ? Palette.ink : Palette.mist)
                            .accessibilityHidden(true)
                        label
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(picked ? .isSelected : [])
                .listRowBackground(picked ? Palette.selected : Palette.raised)
            } else {
                rowLink
                    // Harbour's rows end in their own control or a size, never a chevron.
                    .navigationLinkIndicatorVisibility(.hidden)
                    // Set here, so the row beside an open detail keeps its selection fill.
                    .listRowBackground(selection.wrappedValue == record.id ? Palette.selected : Palette.raised)
            }
        }
        .swipeActions(edge: .trailing) {
            // No destructive role: it would animate the row away before the owner has chosen.
            Button("Remove", systemImage: "trash") { askToRemove() }
                .tint(Palette.fault)
        }
        .swipeActions(edge: .leading) { stateAction }
        .contextMenu {
            // One row of tiles, as Photos and Notes set short actions: three short words in a
            // full-width list left half the menu empty (owner, 2026-11-19). The list's pale
            // selection tint would otherwise colour these icons at about 1.2:1.
            ControlGroup {
                stateAction
                if let url = URL(string: record.url) {
                    Button("Copy link", systemImage: "doc.on.doc") { Clipboard.copy(url) }
                    ShareLink("Share link", item: url)
                }
            }
            .tint(Palette.ink)
            Divider()
            // Outside the ink: a destructive item draws its icon in the system red with its words.
            Button("Remove…", systemImage: "trash", role: .destructive) { askToRemove() }
                .tint(Palette.fault)
        }
    }

    /// A row in a pushed list on a phone pushes its detail itself: the split view dropped the
    /// selection there, so rows in Show all and Finished's folds did nothing (2026-11-19).
    @ViewBuilder private var rowLink: some View {
        if pushed, width == .compact, let id = record.id {
            NavigationLink { DetailView(id: id, model: model) } label: { label }
        } else {
            NavigationLink(value: record.id ?? -1) { label }
        }
    }

    private var label: some View {
        let reading = model.reading(for: record)
        // At accessibility sizes the trailing figure moves under the name, which needs the width.
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            VStack(alignment: .leading, spacing: 3) {
                Text(highlighted(record.displayName))
                    .font(.legible(.body, weight: .medium))
                    .foregroundStyle(Palette.ink)
                    // At accessibility sizes a one-line name keeps only a few letters.
                    .lineLimit(size.isAccessibilitySize ? 3 : 1)
                    .truncationMode(.middle)
                meta(reading)
                    .font(.legible(.footnote))
                    .foregroundStyle(record.state == .failed ? Palette.fault : Palette.slate)
                    .lineLimit(size.isAccessibilitySize ? 3 : 1)
                    .monospacedDigit()
                    .contentTransition(.identity)
                    .labelStyle(TightLabel())
                // A paused or waiting download keeps its line, grey and still, so its place on the
                // way shows.
                if record.state == .active || record.state == .paused || (record.state == .queued && reading.received > 0), let total = reading.total, total > 0 {
                    FerryLine(fraction: Double(reading.received) / Double(total), speed: record.state == .active ? reading.bytesPerSecond : nil)
                }
            }
            if !size.isAccessibilitySize { Spacer(minLength: 0) }
            if record.state == .active, let percent = reading.percent {
                Text("\(percent)%").font(.legible(.subheadline, weight: .medium)).monospacedDigit().contentTransition(.identity)
                    .foregroundStyle(Palette.ink)
                    // One column width for 1% and 100%, so every row's line ends at one place.
                    .frame(minWidth: size.isAccessibilitySize ? nil : 44, alignment: .trailing)
            }
            if record.state == .completed, let total = record.totalBytes {
                Text(Format.bytes(total)).font(.legible(.subheadline)).foregroundStyle(Palette.slate)
            }
            if picks == nil { rowButton }
        }
        .frame(minHeight: 44)
    }

    /// Harbour's row control: an icon with a 44-point target that acts in place, while the rest
    /// of the row opens the detail. A queued row waits its turn and has none.
    /// What the row's state lets the owner do, one table for the row key, the swipe and the
    /// press-and-hold menu.
    private var action: (title: String, icon: String, run: () -> Void)? {
        guard let id = record.id else { return nil }
        return switch record.state {
        // Held for its time or for room: the owner can start it now, which drops the wait.
        case .queued where model.canStartNow(record): ("Start now", "play.fill", { model.resume(id) })
        case .active, .queued: ("Pause", "pause.fill", { model.pause(id) })
        case .paused: ("Resume", "play.fill", { model.resume(id) })
        case .failed where record.checksumMismatch: ("Download again", "arrow.clockwise", { model.downloadAgain(id) })
        case .failed: ("Retry", "arrow.clockwise", { model.retry(id) })
        case .completed: nil
        }
    }

    /// The row's own key; a queued row waits its turn and has none, its Pause is in the menus.
    @ViewBuilder private var rowButton: some View {
        if record.state != .queued, let action {
            Button(action: action.run) {
                Image(systemName: action.icon)
                    .font(.system(size: 17, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(Palette.ink)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(action.title)
            .accessibilityIdentifier("row \(action.title)")
            .padding(.trailing, -6)
        }
    }

    @ViewBuilder private var stateAction: some View {
        if let action {
            // Outline in the menu, beside Copy and Share; the row's own key stays filled.
            Button(action.title, systemImage: action.icon.replacingOccurrences(of: ".fill", with: ""), action: action.run)
        }
    }

    private func askToRemove() {
        guard let id = record.id else { return }
        switch removeChoice {
        case .ask: model.confirmingRemoval = record
        case .keepFile: model.remove(id, deleteFile: false)
        case .deleteFile: model.remove(id, deleteFile: true)
        }
    }

    /// "117 MB of 6.2 GB · " for a download that already has bytes, or nothing.
    private func kept(_ reading: LiveMeter.Reading) -> String {
        guard reading.received > 0 else { return "" }
        return "\(Format.bytes(reading.received))\(reading.total.map { " of \(Format.bytes($0))" } ?? "") · "
    }

    @ViewBuilder private func meta(_ reading: LiveMeter.Reading) -> some View {
        switch record.state {
        case .active where !model.online:
            // What it keeps leads, so a held download never looks as if its progress was lost.
            Label(kept(reading) + (model.waitReason(for: record) ?? ""), systemImage: model.hold?.symbol ?? "wifi.slash")
        case .active where model.checking[record.id ?? -1] != nil:
            Text("Checking the file · \(model.checking[record.id ?? -1] ?? 0)%")
        case .active where record.kind == .torrent && reading.received == 0:
            // A magnet has no server to connect to: peers give the file list, then the bytes.
            // A .torrent file brought its size; a bare magnet learns it from peers.
            let size = record.totalBytes.map { " · \(Format.bytes($0))" } ?? ""
            // Short, so the size still fits beside the row's key (iPhone 17, 2026-11-30).
            // "File list from" only while the list is still to come: with a .torrent's size known,
            // it claimed a list that had already arrived (simulator, 2026-12-01).
            let peers = Format.peers(record.peers)
            Label(record.peers == 0 ? "Finding peers\(size)" : record.totalBytes == nil ? "File list from \(peers)" : "\(peers)\(size)",
                  systemImage: "person.2")
        case .active where reading.received == 0:
            // Asking the server for the file; "Zero kB" would read as an empty file.
            Label(record.host.map { "Connecting to \($0)" } ?? "Connecting…", systemImage: "circle.dotted")
        case .active:
            let total = reading.total.map { " of \(Format.bytes($0))" } ?? ""
            let left = reading.minutesLeft.map { " · \(Format.minutes($0))" } ?? ""
            let peers = record.kind == .torrent ? " · \(Format.peers(record.peers))" : ""
            Text("\(Format.bytes(reading.received))\(total)\(left)\(peers)")
        case .queued:
            if let reason = model.waitReason(for: record) {
                // Each wait wears the glyph of what it waits for, as Harbour's rows do.
                Label(kept(reading) + reason, systemImage: model.hold?.symbol ?? "arrow.clockwise")
            } else if let after = record.startAfter, after > .now {
                Label("Starts after \(after.timeIntervalSinceNow < 86_400 ? Format.clock(after) : Format.day(after))",
                      systemImage: "clock")
            } else if record.waitsForRoom, let total = record.totalBytes, let free = model.freeSpace,
                      total - record.receivedBytes > free {
                Label("Waiting for room · needs \(Format.bytes(total - record.receivedBytes - free)) more", systemImage: "internaldrive")
            } else {
                let next = model.queue.first { $0.state == .queued && model.canStart($0) }?.id == record.id
                let word = next ? "Starts next" : "Waiting"
                // A download that already has bytes says how many, so a slot given to another
                // never looks as if its progress was lost.
                if record.receivedBytes > 0, let total = record.totalBytes {
                    Text("\(word) · \(Format.bytes(record.receivedBytes)) of \(Format.bytes(total))")
                } else {
                    Text(record.totalBytes.map { "\(word) · \(Format.bytes($0))" } ?? word)
                }
            }
        case .paused:
            // Nothing arrived yet: its size alone, not "0 bytes of 8 MB".
            let size = record.totalBytes.map { total in
                record.receivedBytes > 0 ? " · \(Format.bytes(record.receivedBytes)) of \(Format.bytes(total))" : " · \(Format.bytes(total))"
            } ?? ""
            Label("Paused\(size)", systemImage: "pause.fill")
        case .failed:
            Label(Fault(record.lastError).short, systemImage: "exclamationmark.triangle")
        case .completed:
            let time = record.finishedAt.map(Format.clock) ?? ""
            if record.seedGoal != nil {
                // Nothing sent yet: "Sharing" alone, not "0 bytes sent".
                Label(record.uploadedBytes > 0 ? "Sharing · \(Format.bytes(record.uploadedBytes)) sent" : "Sharing",
                      systemImage: "arrow.up.circle")
            } else if record.sha256 != nil, !record.checksumMismatch {
                Text("\(time) · \(Image(systemName: "checkmark")) checksum matches")
            } else {
                Text([time, record.host.map { "from \($0)" }].compactMap { $0 }.joined(separator: " · "))
            }
        }
    }
}

enum RemoveChoice: String, CaseIterable, Identifiable {
    case ask, keepFile, deleteFile
    var id: Self { self }
    var title: String {
        switch self {
        case .ask: "Ask"
        case .keepFile: "Keep the file"
        case .deleteFile: "Delete the file"
        }
    }
}

extension View {
    /// Two plain choices, the destructive one first, each saying what happens to the file.
    /// It lives above the lists, so a row that re-renders cannot take the dialog with it.
    func removeConfirmation(model: AppModel) -> some View {
        let shown = Binding(get: { model.confirmingRemoval != nil }, set: { if !$0 { model.confirmingRemoval = nil } })
        // Read fresh by id: a download that finished while the question was open is offered
        // the keep-or-delete choice, not "What has arrived so far is deleted".
        let record = model.removalSubject.flatMap { subject in subject.id.flatMap(model.download) ?? subject }
        let id = record?.id ?? -1
        let finished = record?.state == .completed
        let size = record?.totalBytes.map { "The \(Format.bytes($0)) file" } ?? "The file"
        return confirmSheet(
            "Remove \(record?.displayName ?? "this download")?",
            isPresented: shown,
            message: finished ? "\(size) is in the \(SaveFolder.name(of: record?.folder)) folder. Deleted files skip Recently Deleted. You can undo for a few seconds."
                : (record?.receivedBytes ?? 0) > 0 ? "What has arrived so far is deleted." : "Nothing has downloaded yet.",
            footnote: finished ? "Change what Remove does in Settings." : nil,
            choices: finished
                ? [ConfirmChoice(title: "Remove and delete file", role: .destructive) { model.remove(id, deleteFile: true) },
                   ConfirmChoice(title: "Remove from list, keep file") { model.remove(id, deleteFile: false) }]
                : [ConfirmChoice(title: "Remove download", role: .destructive) { model.remove(id, deleteFile: true) }]
        )
    }
}

/// One centred group a little above the middle: the mark, one heading, one line, Paste link.
private struct FirstRun: View {
    @Binding var adding: Bool
    @State private var linkCopied = false

    var body: some View {
        VStack(spacing: 10) {
            Mark()
                .frame(height: 48)
                .accessibilityHidden(true)
            Text("Nothing downloading yet").font(.legible(.title3, weight: .semibold)).foregroundStyle(Palette.ink)
            Text("Copy a link and paste it here, or share one to Ferry from your browser.")
                .font(.legible(.subheadline))
                .foregroundStyle(Palette.slate)
                .multilineTextAlignment(.center)
            Button("Paste link", systemImage: "doc.on.clipboard") { adding = true }
                .buttonStyle(.primary)
                .fixedSize()
                .padding(.top, 10)
            if linkCopied {
                Text("A link is on your clipboard. Tap Paste link to check it first.")
                    .font(.legible(.footnote))
                    .foregroundStyle(Palette.slate)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
            }
        }
        .padding(.horizontal, 40)
        .offset(y: -40)
        .task { linkCopied = await Clipboard.hasFreshLink() }
        // A link copied in another app shows here on the way back.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { linkCopied = await Clipboard.hasFreshLink() }
        }
    }
}

/// When the last download lands: what today achieved, in facts, then out of the way.
private struct AllDone: View {
    let today: [DownloadRecord]
    let showFinished: () -> Void

    var body: some View {
        let bytes = Summary.bytes(today)
        let checked = today.filter { $0.sha256 != nil }
        // Only claim every checksum matched when each file had one and none was kept anyway.
        let allMatch = checked.count == today.count && !checked.contains { $0.checksumMismatch }
        VStack(spacing: 10) {
            Mark()
                .frame(height: 48)
                .accessibilityHidden(true)
            Text(today.count == 1 ? "1 download finished" : "All \(today.count) finished")
                .font(.legible(.title3, weight: .semibold))
                .foregroundStyle(Palette.ink)
            Text("\(Format.bytes(bytes)) arrived today\(allMatch ? ", every checksum matching" : "").")
                .font(.legible(.subheadline))
                .foregroundStyle(Palette.slate)
                .multilineTextAlignment(.center)
            Button("Show in Finished", action: showFinished)
                .buttonStyle(.tonal)
                .fixedSize()
                .padding(.top, 10)
        }
        .padding(.horizontal, 40)
        .offset(y: -40)
    }
}
