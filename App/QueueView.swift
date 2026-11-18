import FerryKit
import SwiftUI

struct QueueView: View {
    let model: AppModel
    @Binding var adding: Bool
    @Binding var settings: Bool
    var showFinished: () -> Void = {}

    private var attention: [DownloadRecord] { model.queue.filter { $0.state == .failed } }
    private var downloading: [DownloadRecord] { model.queue.filter { $0.state == .active } }
    private var upNext: [DownloadRecord] { model.queue.filter { $0.state == .queued || $0.state == .paused } }

    var body: some View {
        SelectableList {
            // Only while something is moving or waiting; a queue of faults has no progress to show.
            if model.queue.contains(where: { $0.state == .active || $0.state == .queued }) {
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
            ToolbarItem(placement: .topBarLeading) {
                Button("Settings", systemImage: "gearshape") { settings = true }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Add", systemImage: "plus") { adding = true }
            }
        }
    }
}

/// The full-width ferry line for the whole queue, and the rate in ink in the line beneath.
private struct QueueHeader: View {
    let model: AppModel

    var body: some View {
        let reading = model.queueReading
        let waiting = model.queue.filter { $0.state == .queued || $0.state == .paused }.count
        VStack(alignment: .leading, spacing: 8) {
            if !model.queue.isEmpty {
                FerryLine(fraction: reading.total.map { $0 > 0 ? Double(reading.received) / Double($0) : 0 } ?? 0, speed: reading.bytesPerSecond)
                // One Text, so at large sizes it wraps as a sentence instead of splitting into columns.
                rateLine(reading, waiting: waiting)
                .font(.legible(.subheadline))
                .foregroundStyle(Palette.slate)
                .monospacedDigit()
                .contentTransition(.identity)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func rateLine(_ reading: LiveMeter.Reading, waiting: Int) -> Text {
        // Each part only when it says something: no "0 up next" beside the last download.
        var parts: [String] = []
        if waiting > 0 { parts.append("\(waiting) up next") }
        if let seconds = reading.secondsLeft, model.queue.allSatisfy({ $0.totalBytes != nil }) {
            parts.append("queue finishes about \(Format.clock(Date().addingTimeInterval(seconds)))")
        }
        let rest = parts.joined(separator: " · ")
        guard let speed = reading.bytesPerSecond, speed > 0 else { return Text(rest) }
        let rate = Text(Format.speed(speed)).font(.legible(.subheadline, weight: .semibold)).foregroundStyle(Palette.ink)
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

    var body: some View {
        if !rows.isEmpty {
            Section {
                let shown = rows.count > limit ? Array(rows.prefix(2)) : rows
                ForEach(shown) { record in
                    DownloadRow(record: record, model: model)
                }
                if rows.count > limit {
                    NavigationLink {
                        SectionList(title: title, rows: rows, model: model)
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
            if rows.allSatisfy({ $0.state == .failed }) {
                Button { rows.compactMap(\.id).forEach(model.retry) } label: {
                    Text("Retry all \(rows.count)").frame(maxWidth: .infinity)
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

    static func count(_ rows: [DownloadRecord]) -> String {
        let files = rows.count == 1 ? "1 file" : "\(rows.count) files"
        let bytes = Self.bytes(rows)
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
                NavigationLink(value: record.id ?? -1) { label }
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
                    Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.url = url }
                    ShareLink("Share", item: url)
                }
            }
            .tint(Palette.ink)
            Divider()
            // Outside the ink: a destructive item draws its icon in the system red with its words.
            Button("Remove…", systemImage: "trash", role: .destructive) { askToRemove() }
                .tint(Palette.fault)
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
                // A paused download keeps its line, grey and still, so its place on the way shows.
                if record.state == .active || record.state == .paused, let total = reading.total, total > 0 {
                    FerryLine(fraction: Double(reading.received) / Double(total), speed: record.state == .active ? reading.bytesPerSecond : nil)
                }
            }
            if !size.isAccessibilitySize { Spacer(minLength: 0) }
            if record.state == .active, let percent = reading.percent {
                Text("\(percent)%").font(.legible(.subheadline, weight: .medium)).monospacedDigit().contentTransition(.identity)
                    .foregroundStyle(Palette.ink)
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
            Button(action.title, systemImage: action.icon, action: action.run)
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

    @ViewBuilder private func meta(_ reading: LiveMeter.Reading) -> some View {
        switch record.state {
        case .active where !model.online:
            Label(model.waitReason(for: record) ?? "", systemImage: "wifi.slash")
        case .active where model.checking[record.id ?? -1] != nil:
            Text("Checking checksum · \(model.checking[record.id ?? -1] ?? 0)%")
        case .active where reading.received == 0:
            // Asking the server for the file; "Zero kB" would read as an empty file.
            Label(record.host.map { "Connecting to \($0)" } ?? "Connecting…", systemImage: "circle.dotted")
        case .active:
            let total = reading.total.map { " of \(Format.bytes($0))" } ?? ""
            let left = reading.minutesLeft.map { " · \(Format.minutes($0))" } ?? ""
            Text("\(Format.bytes(reading.received))\(total)\(left)")
        case .queued:
            if let reason = model.waitReason(for: record) {
                // Each wait wears the glyph of what it waits for, as Harbour's rows do.
                Label(reason, systemImage: model.online ? "arrow.clockwise" : "wifi.slash")
            } else {
                let next = model.queue.first { $0.state == .queued }?.id == record.id
                let word = next ? "Starts next" : "Waiting"
                Text(record.totalBytes.map { "\(word) · \(Format.bytes($0))" } ?? word)
            }
        case .paused:
            Label(record.totalBytes.map { "Paused · \(Format.bytes(record.receivedBytes)) of \(Format.bytes($0))" } ?? "Paused", systemImage: "pause.fill")
        case .failed:
            Label(Fault(record.lastError).short, systemImage: "exclamationmark.triangle")
        case .completed:
            let time = record.finishedAt.map(Format.clock) ?? ""
            if record.sha256 != nil, !record.checksumMismatch {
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
        let record = model.confirmingRemoval
        let id = record?.id ?? -1
        let finished = record?.state == .completed
        let size = record?.totalBytes.map { "The \(Format.bytes($0)) file" } ?? "The file"
        return confirmSheet(
            "Remove \(record?.displayName ?? "this download")?",
            isPresented: shown,
            message: finished ? "\(size) is in the \(SaveFolder.name(of: record?.folder)) folder. A deleted file goes to no bin." : "What has arrived so far is deleted.",
            footnote: finished ? "Change what Remove does in Settings." : nil,
            choices: finished
                ? [ConfirmChoice(title: "Remove download and file", role: .destructive) { model.remove(id, deleteFile: true) },
                   ConfirmChoice(title: "Remove from list, keep file") { model.remove(id, deleteFile: false) }]
                : [ConfirmChoice(title: "Remove download", role: .destructive) { model.remove(id, deleteFile: true) }]
        )
    }
}

/// Ferry's own sentence for an engine error; the server's raw words stay in the details.
extension DownloadRecord {
    /// Failed on a checksum mismatch: the way out is Download again, not Retry. The same rule as
    /// `Fault`'s headline, without its regex, for row bodies that redraw every second.
    var checksumMismatch: Bool {
        guard let error = lastError else { return false }
        return error.contains("checksumMismatch") && !error.contains("httpStatus(")
    }
}

struct Fault {
    let headline: String
    let short: String
    let detail: String
    let pasteNewLink: Bool
    /// A checksum mismatch: retrying would only re-check the same bytes, so the way out is
    /// Download again, or Keep anyway behind a confirmation.
    var checksum: Bool { headline == Self.checksumHeadline }
    static let checksumHeadline = "This file does not match its checksum"

    init(_ raw: String?) {
        let raw = raw ?? ""
        let status = raw.firstMatch(of: /httpStatus\((\d+)\)/).flatMap { Int($0.1) }
        switch status {
        case 404?, 410?:
            self.init("This file is no longer on the server", "No longer on the server",
                      "Nothing was saved. Retry uses the same link; if the file moved, use its new one.", true)
        case 401?, 403?:
            self.init("The server refused the download", "Server refused · \(status ?? 0)",
                      "The link may have expired or need a sign-in. Get a fresh link where you found this one.", true)
        case let code? where code >= 500:
            self.init("The server had a problem", "Server error · \(code)", "This is on the server's side. Retry in a while.", false)
        case let code?:
            self.init("The server refused the download", "Server refused · \(code)", "Retry, or get a fresh link where you found this one.", true)
        case nil where raw.contains("checksumMismatch"):
            self.init(Self.checksumHeadline, "Does not match its checksum",
                      "It may be damaged or changed on the way. Ferry keeps it out of the Ferry folder so nothing opens it by mistake.", false)
        case nil where raw.contains("notEnoughSpace"):
            let needed = raw.firstMatch(of: /notEnoughSpace\(needed: (\d+)\)/).flatMap { Int64($0.1) }
            let amount = needed.map(Format.bytes) ?? "some space"
            self.init("Not enough space", "Needs \(amount) more space",
                      "Free up \(amount) on this \(UIDevice.current.localizedModel), then retry. Nothing was downloaded.", false)
        case nil where raw.contains("io(errno: 28)"):
            self.init("Not enough space", "Not enough space", "Free up space, then retry; what arrived so far is kept.", false)
        case nil where raw.contains("validatorChanged"):
            self.init("The file changed on the server", "Changed on the server", "Retry starts it again from the beginning.", false)
        default:
            self.init("The download stopped", "Stopped", "Retry picks up where it left off.", false)
        }
    }

    /// What the server said, in words, for the detail's "From the server" row.
    /// Nil when the fault is not the server's answer, such as a checksum mismatch.
    static func reply(_ raw: String?) -> String? {
        guard let status = raw?.firstMatch(of: /httpStatus\((\d+)\)/).flatMap({ Int($0.1) }) else { return nil }
        return "\(status) · \(HTTPURLResponse.localizedString(forStatusCode: status))"
    }

    /// The two hashes of a checksum mismatch, from the engine's error text.
    static func hashes(_ raw: String?) -> (expected: String, actual: String)? {
        guard let match = raw?.firstMatch(of: /checksumMismatch\(expected: "([0-9a-fA-F]+)", actual: "([0-9a-fA-F]+)"\)/) else { return nil }
        return (String(match.1), String(match.2))
    }

    /// "8f3c…a91e": the ends of a hash, which is how people compare them.
    static func short(_ hash: String) -> String {
        hash.count > 10 ? "\(hash.prefix(4))…\(hash.suffix(4))" : hash
    }

    private init(_ headline: String, _ short: String, _ detail: String, _ paste: Bool) {
        self.headline = headline
        self.short = short
        self.detail = detail
        pasteNewLink = paste
    }
}

/// One centred group a little above the middle: the mark, one heading, one line, Paste link.
private struct FirstRun: View {
    @Binding var adding: Bool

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
            // hasURLs asks without reading, so no paste prompt appears until Paste link.
            if UIPasteboard.general.hasURLs {
                Text("A link is on your clipboard. You see its size before it starts.")
                    .font(.legible(.footnote))
                    .foregroundStyle(Palette.slate)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
            }
        }
        .padding(.horizontal, 40)
        .offset(y: -40)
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
            Text(today.count == 1 ? "It finished" : "All \(today.count) finished")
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
