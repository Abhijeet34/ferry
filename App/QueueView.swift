import FerryKit
import SwiftUI

struct QueueView: View {
    let model: AppModel
    @Binding var adding: Bool
    @Binding var settings: Bool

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

            if !model.online && model.queue.contains(where: { $0.state == .queued || $0.state == .active }) {
                Section {
                    Label("No connection. Downloads wait for it and start on their own.", systemImage: "wifi.slash")
                        .font(.legible(.subheadline))
                        .foregroundStyle(Palette.slate)
                }
                .listRowBackground(Color.clear)
            }
            ShortSection(title: "Needs attention", rows: attention, model: model, attention: true)
            ShortSection(title: "Downloading", rows: downloading, model: model, limit: .max)
            ShortSection(title: "Up next", rows: upNext, model: model)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Palette.ground)
        .overlay {
            if model.queue.isEmpty { FirstRun(adding: $adding) }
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
            parts.append("done about \(Format.clock(Date().addingTimeInterval(seconds)))")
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

    var body: some View {
        if !rows.isEmpty {
            Section {
                let shown = rows.count > limit ? Array(rows.prefix(2)) : rows
                ForEach(shown) { record in
                    DownloadRow(record: record, model: model)
                }
                if rows.count > limit {
                    NavigationLink("Show all \(rows.count)") {
                        SectionList(title: title, rows: rows, model: model)
                    }
                    .font(.legible(.body))
                }
            } header: {
                SectionHeader(title: title, count: Summary.count(rows), color: attention ? Palette.fault : Palette.slate)
            }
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
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Palette.ground)
        .navigationTitle(title)
        .toolbar {
            if rows.allSatisfy({ $0.state == .failed }) {
                ToolbarItem(placement: .bottomBar) {
                    Button("Retry all \(rows.count)") { rows.compactMap(\.id).forEach(model.retry) }
                }
            }
        }
    }
}

/// Counts that say their unit: "4 files, 4.9 GB".
enum Summary {
    static func count(_ rows: [DownloadRecord]) -> String {
        let files = rows.count == 1 ? "1 file" : "\(rows.count) files"
        let bytes = rows.reduce(Int64(0)) { $0 + ($1.totalBytes ?? 0) }
        return bytes > 0 ? "\(files), \(Format.bytes(bytes))" : files
    }
}

/// One download in a list. The whole row opens the detail; the trailing button acts in place.
struct DownloadRow: View {
    let record: DownloadRecord
    let model: AppModel
    @AppStorage("removeChoice") private var removeChoice = RemoveChoice.ask
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.downloadPicks) private var picks

    var body: some View {
        // While picking, a tap ticks the row; a link's chevron would promise a detail it does not open.
        Group {
            if picks != nil {
                label
            } else {
                NavigationLink(value: record.id ?? -1) { label }
            }
        }
        .swipeActions(edge: .trailing) {
            // No destructive role: it would animate the row away before the owner has chosen.
            Button("Remove", systemImage: "trash") { askToRemove() }
                .tint(Palette.fault)
        }
        .swipeActions(edge: .leading) { stateAction }
        .contextMenu {
            stateAction
            if let url = URL(string: record.url) {
                Button("Copy link", systemImage: "doc.on.doc") { UIPasteboard.general.url = url }
                ShareLink("Share link", item: url)
            }
            Divider()
            Button("Remove…", systemImage: "trash", role: .destructive) { askToRemove() }
        }
    }

    private var label: some View {
        let reading = model.reading(for: record)
        // At accessibility sizes the trailing figure moves under the name, which needs the width.
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            VStack(alignment: .leading, spacing: 3) {
                Text(record.displayName)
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
                if record.state == .active, let total = reading.total, total > 0 {
                    FerryLine(fraction: Double(reading.received) / Double(total), speed: reading.bytesPerSecond)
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
        }
        .frame(minHeight: 44)
    }

    @ViewBuilder private var stateAction: some View {
        if let id = record.id {
            switch record.state {
            case .active, .queued: Button("Pause", systemImage: "pause.fill") { model.pause(id) }
            case .paused: Button("Resume", systemImage: "play.fill") { model.resume(id) }
            case .failed where Fault(record.lastError).checksum:
                Button("Download again", systemImage: "arrow.clockwise") { model.downloadAgain(id) }
            case .failed: Button("Retry", systemImage: "arrow.clockwise") { model.retry(id) }
            case .completed: EmptyView()
            }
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
        case .active where model.checking[record.id ?? -1] != nil:
            Text("Checking checksum · \(model.checking[record.id ?? -1] ?? 0)%")
        case .active where reading.received == 0:
            // Asking the server for the file; "Zero kB" would read as an empty file.
            Text("Connecting…")
        case .active:
            let total = reading.total.map { " of \(Format.bytes($0))" } ?? ""
            let left = reading.minutesLeft.map { " · \(Format.minutes($0))" } ?? ""
            Text("\(Format.bytes(reading.received))\(total)\(left)")
        case .queued:
            if let reason = model.waitReason(for: record) {
                Text(reason)
            } else {
                Text(record.totalBytes.map { "Waiting · \(Format.bytes($0))" } ?? "Waiting")
            }
        case .paused:
            Label(record.totalBytes.map { "Paused · \(Format.bytes(record.receivedBytes)) of \(Format.bytes($0))" } ?? "Paused", systemImage: "pause.fill")
        case .failed:
            Label(Fault(record.lastError).short, systemImage: "exclamationmark.triangle")
        case .completed:
            Text([record.finishedAt.map(Format.clock), record.host].compactMap { $0 }.joined(separator: " · "))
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
        return confirmationDialog(Text("Remove \(model.confirmingRemoval?.displayName ?? "this download")?"), isPresented: shown, titleVisibility: .visible, presenting: model.confirmingRemoval) { record in
            if record.state == .completed {
                Button("Remove download and file", role: .destructive) { model.remove(record.id ?? -1, deleteFile: true) }
                Button("Remove from list, keep file") { model.remove(record.id ?? -1, deleteFile: false) }
            } else {
                Button("Remove download", role: .destructive) { model.remove(record.id ?? -1, deleteFile: true) }
            }
        } message: { record in
            Text(record.state == .completed ? "A deleted file goes to no bin. Change what Remove does in Settings." : "What has arrived so far is deleted.")
        }
    }
}

/// Ferry's own sentence for an engine error; the server's raw words stay in the details.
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
                      "It may be damaged or changed on the way. Download it again.", false)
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
            Image(systemName: "arrow.down.to.line")
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(Palette.signal)
                .accessibilityHidden(true)
            Text("Nothing downloading yet").font(.legible(.title3, weight: .semibold)).foregroundStyle(Palette.ink)
            Text("Copy a link and paste it here, or share one to Ferry from your browser.")
                .font(.legible(.subheadline))
                .foregroundStyle(Palette.slate)
                .multilineTextAlignment(.center)
            Button("Paste link", systemImage: "doc.on.clipboard") { adding = true }
                .buttonStyle(.primary)
                .padding(.top, 10)
        }
        .padding(.horizontal, 40)
        .offset(y: -40)
    }
}
