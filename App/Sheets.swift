import FerryKit
import SwiftUI

/// Search over the Queue and Finished. Before typing, the filters sit as a list with live
/// counts; a chosen filter becomes a token in the field.
struct SearchView: View {
    let model: AppModel
    @State private var text = ""
    @State private var tokens: [FilterToken] = []

    var body: some View {
        SelectableList {
            if text.isEmpty && tokens.isEmpty {
                Section {
                    ForEach(FilterToken.all.filter { (model.counts[$0.filter] ?? 0) > 0 }) { token in
                        Button { tokens = [token] } label: {
                            LabeledContent(token.title, value: "\(model.counts[token.filter] ?? 0)")
                                .foregroundStyle(Palette.ink)
                        }
                        .frame(minHeight: 44)
                    }
                } header: {
                    Text("Show only").textCase(nil).font(.legible(.subheadline, weight: .semibold))
                }
            } else {
                ForEach(groups, id: \.title) { group in
                    Section {
                        ForEach(group.rows) { DownloadRow(record: $0, model: model) }
                    } header: {
                        Text(group.title).textCase(nil).font(.legible(.subheadline, weight: .semibold))
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Palette.ground)
        .overlay {
            if (!text.isEmpty || !tokens.isEmpty) && groups.isEmpty {
                ContentUnavailableView.search(text: text)
            }
        }
        .navigationTitle("Search")
        // Pinned under the title: the tab-bar field does not appear with the side tab rail.
        .searchable(text: $text, tokens: $tokens, placement: .navigationBarDrawer(displayMode: .always), prompt: "Name or site") { token in
            Text(token.title)
        }
    }

    private var results: [DownloadRecord] {
        let byText = text.trimmingCharacters(in: .whitespaces).isEmpty ? nil : model.search(text)
        let byToken = tokens.first.map { model.downloads(matching: $0.filter) }
        switch (byText, byToken) {
        case let (text?, token?):
            let ids = Set(token.compactMap(\.id))
            return text.filter { ids.contains($0.id ?? -1) }
        case let (text?, nil): return text
        case let (nil, token?): return token
        case (nil, nil): return []
        }
    }

    /// Grouped the way the app is: Downloading, Up next, Needs attention, Finished.
    private var groups: [(title: String, rows: [DownloadRecord])] {
        let rows = results
        return [
            ("Downloading", rows.filter { $0.state == .active }),
            ("Up next", rows.filter { $0.state == .queued || $0.state == .paused }),
            ("Needs attention", rows.filter { $0.state == .failed }),
            ("Finished", rows.filter { $0.state == .completed }),
        ].filter { !$0.rows.isEmpty }
    }
}

struct FilterToken: Identifiable, Hashable {
    let filter: Store.Filter
    var id: Store.Filter { filter }
    var title: String {
        switch filter {
        case .downloading: "Downloading"
        case .paused: "Paused"
        case .needsAttention: "Needs attention"
        case .seeding: "Seeding"
        case .finishedToday: "Finished today"
        case .torrents: "Torrents"
        }
    }
    static let all = Store.Filter.allCases.map(FilterToken.init)
}

/// New download: paste or type a link, see what the server says, then download.
struct AddSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var checksum = ""
    @State private var probe: ProbeState = .empty
    @State private var probing: Task<Void, Never>?

    enum ProbeState: Equatable {
        case empty, checking, ready(ProbeResult), notAFile, refused(String), torrent
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Link", text: $link, axis: .vertical)
                        .font(.legible(.body))
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .lineLimit(1...3)
                    PasteButton(payloadType: URL.self) { urls in
                        if let url = urls.first { link = url.absoluteString }
                    }
                    .labelStyle(.titleAndIcon)
                } footer: {
                    status
                }
                if case .ready(let result) = probe {
                    Section {
                        LabeledContent("Save as", value: result.fileName)
                        if let host = URL(string: link)?.host() { LabeledContent("From", value: host) }
                        LabeledContent("Size", value: result.length.map(Format.bytes) ?? "Unknown until it arrives")
                        if let length = result.length, let free = freeSpace {
                            LabeledContent("Free after download", value: free >= length ? Format.bytes(free - length) : "Not enough space")
                        }
                    }
                    if let existing {
                        Section {
                            // The check's own description is "Selected"; the line is represented by its words.
                            let already = "You already have this, from \(existing.finishedAt.map(Format.clock) ?? "earlier")"
                            Label(already, systemImage: "checkmark.circle.fill")
                                .accessibilityRepresentation { Text(already) }
                                .foregroundStyle(Palette.slate)
                        }
                    }
                    Section {
                        TextField("SHA-256 (optional)", text: $checksum)
                            .font(.legible(.footnote).monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } footer: {
                        Text("Paste the checksum the site publishes, and Ferry checks the file against it.")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Palette.ground)
            .navigationTitle("New download")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button(action: download) {
                    Text(downloadTitle).frame(maxWidth: .infinity)
                }
                .buttonStyle(.primary)
                .disabled(!canDownload)
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
                .bottomBarBacking()
            }
            .onChange(of: link) { _, new in check(new) }
            .onAppear {
                if link.isEmpty, UIPasteboard.general.hasURLs, let url = UIPasteboard.general.url { link = url.absoluteString }
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch probe {
        case .empty: EmptyView()
        case .checking: Label("Asking the server about this link…", systemImage: "ellipsis").foregroundStyle(Palette.slate)
        case .ready(let result):
            Label(result.acceptsRanges ? "Link works · resumes after a drop" : "Link works · starts over if it drops", systemImage: "checkmark")
                .foregroundStyle(Palette.ok)
        case .notAFile: Label("This link opens a web page, not a file.", systemImage: "exclamationmark.triangle").foregroundStyle(Palette.fault)
        case .refused(let why): Label(why, systemImage: "exclamationmark.triangle").foregroundStyle(Palette.fault)
        case .torrent: Label("Torrents and magnet links arrive with the torrent engine.", systemImage: "info.circle").foregroundStyle(Palette.slate)
        }
    }

    private var existing: DownloadRecord? {
        model.finished.first { $0.url == link.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private var freeSpace: Int64? {
        try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
    }

    private var canDownload: Bool {
        if case .ready = probe { return true }
        return false
    }

    private var downloadTitle: String {
        if case .ready(let result) = probe, let length = result.length { return "Download \(Format.bytes(length))" }
        return "Download"
    }

    private func check(_ text: String) {
        probing?.cancel()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() else { probe = .empty; return }
        if scheme == "magnet" || url.pathExtension.lowercased() == "torrent" { probe = .torrent; return }
        guard scheme == "http" || scheme == "https", url.host() != nil else { probe = .empty; return }
        probe = .checking
        probing = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            do {
                let result = try await Probe.run(url, session: session)
                guard !Task.isCancelled else { return }
                probe = result.fileName.lowercased().hasSuffix(".html") || result.fileName.lowercased().hasSuffix(".htm") ? .notAFile : .ready(result)
            } catch {
                guard !Task.isCancelled else { return }
                probe = .refused(Fault(String(describing: error)).headline)
            }
        }
    }

    private func download() {
        do {
            try model.add(link, sha256: checksum)
            dismiss()
        } catch StoreError.invalidChecksum {
            probe = .refused("A SHA-256 is 64 letters and digits; check the one you pasted.")
        } catch {
            probe = .refused("Ferry could not add this link. \(error.localizedDescription)")
        }
    }
}

/// Only settings whose feature exists appear; each later phase adds its own.
struct SettingsSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("removeChoice") private var removeChoice = RemoveChoice.ask

    var body: some View {
        NavigationStack {
            Form {
                Section("Storage") {
                    LabeledContent("Ferry", value: Format.bytes(model.finished.reduce(0) { $0 + ($1.totalBytes ?? 0) }))
                    if let free = try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage {
                        LabeledContent("Free", value: Format.bytes(free))
                    }
                }
                Section("Removing") {
                    Picker("When you remove a download", selection: $removeChoice) {
                        ForEach(RemoveChoice.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.menu)
                }
                Section {
                    NavigationLink("About Ferry") { AboutView() }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Palette.ground)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
        }
    }
}

struct AboutView: View {
    private var version: String {
        let info = Bundle.main.infoDictionary
        return "Version \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 8) {
                    Text("ferry").font(.system(size: 44, weight: .bold, design: .rounded)).foregroundStyle(Palette.ink)
                    Text(version).font(.legible(.footnote)).foregroundStyle(Palette.slate)
                    Text("Files come straight to your \(UIDevice.current.localizedModel).\nNo account, no tracking.")
                        .font(.legible(.subheadline))
                        .multilineTextAlignment(.center)
                        .padding(.top, 6)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .listRowBackground(Color.clear)
            }
            Section {
                NavigationLink("Open-source licences") { LicencesView() }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Palette.ground)
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct LicencesView: View {
    var body: some View {
        List {
            Section("GRDB.swift") {
                Text("Copyright (C) 2015-2025 Gwendal Roué. Released under the MIT License.").font(.legible(.footnote))
            }
        }
        .navigationTitle("Licences")
    }
}

/// Five seconds to take a removal back, above the tab bar.
struct UndoBar: View {
    let model: AppModel

    var body: some View {
        if let pending = model.pendingRemoval {
            HStack {
                Text(pending.title).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Undo") { model.undoRemoval() }
                    .fontWeight(.semibold)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .font(.legible(.subheadline))
            .padding(.leading, 18)
            .padding(.trailing, 8)
            .frame(minHeight: 52)
            .glassEffect(.regular, in: .capsule)
            .padding(.horizontal, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
