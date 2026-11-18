import FerryKit
import QuickLook
import SwiftUI

/// One download. The large figure appears only while progress is the job; a finished file
/// leads with Open, and a fault is said in words with the way out.
struct DetailView: View {
    let id: Int64
    let model: AppModel
    @State private var preview: URL?
    @State private var confirmingKeep = false
    @AppStorage("removeChoice") private var removeChoice = RemoveChoice.ask
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var size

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
        .quickLookPreview($preview)
        .onChange(of: model.pendingRemoval?.record.id) { _, removing in
            if removing == id { dismiss() }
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
                Text("Details").textCase(nil).font(.legible(.subheadline, weight: .semibold))
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom) { actions(record) }
        .toolbar {
            if record.state == .failed, Fault(record.lastError).checksum {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("More", systemImage: "ellipsis") {
                        Button("Keep anyway…", systemImage: "exclamationmark.triangle") { confirmingKeep = true }
                    }
                }
            }
        }
        .confirmationDialog("Keep a file that does not match?", isPresented: $confirmingKeep, titleVisibility: .visible) {
            Button("Keep anyway", role: .destructive) { model.keepAnyway(id) }
        } message: {
            Text("Ferry cannot tell whether it was damaged or changed. It moves to the Ferry folder and stays marked as not matching.")
        }
    }

    @ViewBuilder private func head(_ record: DownloadRecord, _ reading: LiveMeter.Reading) -> some View {
        switch record.state {
        case .completed:
            if Fault(record.lastError).checksum {
                // Kept anyway: never shown as verified.
                Label("Kept \(record.finishedAt.map(Format.clock) ?? "") · does not match its checksum", systemImage: "exclamationmark.triangle")
                    .font(.legible(.subheadline))
                    .foregroundStyle(Palette.fault)
            } else {
                Label("Arrived \(record.finishedAt.map(Format.clock) ?? "")\(record.sha256 != nil ? " · checksum matches" : "")", systemImage: "checkmark.circle.fill")
                    .font(.legible(.subheadline))
                    .foregroundStyle(Palette.ok)
            }
            if let url = model.fileURL(for: record) {
                HStack(spacing: 10) {
                    Button { preview = url } label: { Text("Open").frame(maxWidth: .infinity) }
                        .buttonStyle(.primary)
                    ShareLink(item: url) { Image(systemName: "square.and.arrow.up").frame(width: 30, height: 30) }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .accessibilityLabel("Share")
                }
                .padding(.top, 10)
            }
        case .failed:
            let fault = Fault(record.lastError)
            FaultText(headline: fault.headline, detail: fault.detail)
                .padding(.top, 10)
        case .active where model.checking[id] != nil:
            // Bytes are all here; the file stays private until the hash matches.
            Label("Checking checksum · \(model.checking[id] ?? 0)%", systemImage: "checkmark.shield")
                .font(.legible(.headline, weight: .semibold))
                .foregroundStyle(Palette.ink)
                .monospacedDigit()
                .contentTransition(.identity)
                .padding(.top, 14)
            FerryLine(fraction: Double(model.checking[id] ?? 0) / 100, color: Palette.ok)
            Text("The file opens once it matches. Until then it stays inside Ferry.")
                .font(.legible(.subheadline))
                .foregroundStyle(Palette.slate)
        case .active, .queued, .paused:
            Figure(value: reading.percent.map(String.init) ?? "–", unit: "%")
                .padding(.top, 14)
            if let total = reading.total, total > 0 {
                FerryLine(fraction: Double(reading.received) / Double(total), color: record.state == .active ? Palette.signal : Palette.mist)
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
        case .active:
            let speed = reading.bytesPerSecond.map { " at \(Format.speed($0))" } ?? ""
            return "\(Format.bytes(reading.received))\(of)\(speed)"
        case .paused: return "\(Format.bytes(reading.received))\(of) · paused"
        default: return "\(Format.bytes(reading.received))\(of) · \(model.waitReason(for: record) ?? "waiting its turn")"
        }
    }

    @ViewBuilder private func details(_ record: DownloadRecord) -> some View {
        if record.state == .completed {
            LabeledContent("Saved in") {
                Link(destination: URL(string: "shareddocuments://\(URL.documentsDirectory.path(percentEncoded: true))")!) {
                    Label("Ferry", systemImage: "arrow.up.forward")
                        .labelStyle(TrailingIcon())
                }
            }
            // A file kept anyway finished when the owner chose, not when its bytes arrived.
            if !Fault(record.lastError).checksum, let started = record.startedAt, let finished = record.finishedAt, let total = record.totalBytes {
                let seconds = max(0.1, finished.timeIntervalSince(started))
                LabeledContent("Took", value: "\(Format.duration(seconds)) at \(Format.speed(Double(total) / seconds))")
            }
        }
        if record.state == .failed {
            if let reply = record.serverReply ?? Fault.reply(record.lastError) {
                LabeledContent("From the server", value: reply)
            }
            LabeledContent("Tried", value: record.attempts == 1 ? "once" : "\(record.attempts) times")
        }
        LabeledContent("Link") {
            Text(record.url).lineLimit(1).truncationMode(.middle)
        }
        if let sha = record.sha256 {
            LabeledContent("SHA-256") { Text(sha).lineLimit(1).truncationMode(.middle).monospaced() }
        }
        LabeledContent("Added", value: record.createdAt.formatted(.relative(presentation: .named)))
    }

    private func actions(_ record: DownloadRecord) -> some View {
        // Side by side, the words break at accessibility sizes; stacked, each stays whole.
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            if let id = record.id {
                switch record.state {
                case .active where model.checking[id] != nil:
                    primary("Stop") { model.pause(id) }
                case .active, .queued:
                    primary("Pause") { model.pause(id) }
                case .paused:
                    primary("Resume") { model.resume(id) }
                case .failed where Fault(record.lastError).checksum:
                    primary("Download again") { model.downloadAgain(id) }
                case .failed:
                    primary("Retry") { model.retry(id) }
                case .completed:
                    EmptyView()
                }
            }
            Button(role: .destructive) { askToRemove(record) } label: {
                Text("Remove").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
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
struct FinishedView: View {
    let model: AppModel

    var body: some View {
        SelectableList {
            ForEach(days, id: \.title) { day in
                Section {
                    ForEach(day.rows) { record in
                        DownloadRow(record: record, model: model)
                            .onAppear {
                                if record.id == model.finished.last?.id { model.loadMoreFinished() }
                            }
                    }
                } header: {
                    SectionHeader(title: day.title, count: Summary.count(day.rows))
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Palette.ground)
        .overlay {
            if model.finished.isEmpty {
                ContentUnavailableView("Nothing finished yet", systemImage: "checkmark.circle", description: Text("Files you download appear here when they arrive."))
            }
        }
        .navigationTitle("Finished")
    }

    private var days: [(title: String, rows: [DownloadRecord])] {
        let calendar = Calendar.current
        var groups: [(title: String, rows: [DownloadRecord])] = []
        for record in model.finished {
            let date = record.finishedAt ?? record.updatedAt
            let title: String
            if calendar.isDateInToday(date) { title = "Today" }
            else if calendar.isDateInYesterday(date) { title = "Yesterday" }
            else { title = date.formatted(.dateTime.day().month(.wide).year()) }
            if groups.last?.title == title { groups[groups.count - 1].rows.append(record) } else { groups.append((title, [record])) }
        }
        return groups
    }
}
