import FerryKit
import FerryTorrent
import SwiftUI

/// Search over the Queue and Finished. Before typing, the filters sit as a list with live
/// counts; a chosen filter becomes a token in the field.
struct SearchView: View {
    let model: AppModel
    @Binding var text: String
    @Binding var tokens: [FilterToken]

    var body: some View {
        SelectableList {
            let offered = FilterToken.all.filter { (model.counts[$0.filter] ?? 0) > 0 }
            // No heading over nothing: with no filter to offer, the screen is the field alone,
            // or the empty state when there is nothing to search at all.
            if text.isEmpty && tokens.isEmpty && !offered.isEmpty {
                Section {
                    ForEach(offered) { token in
                        Button { tokens = [token] } label: {
                            // Harbour's compact filter rows: 15 points, the count in slate.
                            HStack {
                                Text(token.title).foregroundStyle(Palette.ink)
                                Spacer()
                                Text("\(model.counts[token.filter] ?? 0)").foregroundStyle(Palette.slate).monospacedDigit()
                            }
                            .font(.legible(.subheadline))
                        }
                        .frame(minHeight: 44)
                        .accessibilityHint(token.hint)
                        // Harbour's compact rows: the 44-point target is the row, with no inset around it.
                        .listRowInsets(.vertical, 0)
                    }
                } header: {
                    // A whole word: "Show only" read as half a sentence above the rows (2026-11-19).
                    Text("Filters").sectionHeading()
                }
                .card()
            } else if !text.isEmpty || !tokens.isEmpty {
                let found = groups
                let count = found.reduce(0) { $0 + $1.rows.count }
                ForEach(found, id: \.title) { group in
                    Section {
                        ForEach(group.rows) { DownloadRow(record: $0, model: model) }
                    } header: {
                        // The count heads the first group, so the results start at the top.
                        VStack(alignment: .leading, spacing: 14) {
                            if group.title == found.first?.title {
                                Text(count == 1 ? "1 result" : "\(count) results")
                                    .font(.legible(.footnote))
                                    .foregroundStyle(Palette.slate)
                            }
                            Text(group.title).font(.legible(.subheadline, weight: .semibold))
                        }
                        .textCase(nil)
                    }
                    .card()
                }
                .environment(\.searchMatch, text.trimmingCharacters(in: .whitespaces))
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Palette.ground)
        .overlay {
            if model.queue.isEmpty && model.finished.isEmpty {
                ContentUnavailableView("Nothing to search yet", systemImage: "magnifyingglass",
                                       description: Text("Downloads can be found here by name or site."))
            } else if (!text.isEmpty || !tokens.isEmpty) && groups.isEmpty {
                ContentUnavailableView.search(text: text)
            }
        }
        .navigationTitle("Search")
        // The field sits under the title, always there, as every other search on the phone.
        .searchable(text: $text, tokens: $tokens, placement: .navigationBarDrawer(displayMode: .always), prompt: "Name or site") { token in
            Text(token.title)
        }
        // Names and hosts are lower case far more often than not.
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()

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
    /// What choosing it does, said by VoiceOver after the row's name.
    var hint: String {
        switch filter {
        case .downloading: "Shows only downloads under way."
        case .paused: "Shows only paused downloads."
        case .needsAttention: "Shows only downloads that need you."
        case .seeding: "Shows only torrents being shared."
        case .finishedToday: "Shows only what finished today."
        case .torrents: "Shows only torrents."
        }
    }
    static let all = Store.Filter.allCases.map(FilterToken.init)
}

/// New download: paste or type a link, see what the server says, then download.
/// Each copied link is offered once. A link Add filled in and the owner then left, or one
/// Ferry copied itself, does not come back each time Add opens; Paste stays one tap away.
/// iOS gives no time of copying, only a count that changes with each copy, so "until the next
/// copy" is the rule, and it holds across relaunches (the count resets only on restart).
enum Clipboard {
    static let offeredKey = "clipboardOffered"

    /// A copy not offered yet that holds a link: typed as one, or text that reads as a web
    /// link, as Notes and Messages copy them. Neither check reads the contents, so no paste
    /// prompt appears.
    static func hasFreshLink() async -> Bool {
        let board = UIPasteboard.general
        guard board.changeCount != UserDefaults.standard.integer(forKey: offeredKey) else { return false }
        if board.hasURLs { return true }
        guard board.hasStrings else { return false }
        // Refused when the owner denied pasting: nothing is offered, and the Paste key still works.
        let found = (try? await board.detectedPatterns(for: [\.probableWebURL])) ?? []
        return found.contains(\.probableWebURL)
    }

    /// The links in the copy, read once `hasFreshLink` said there are some; this read is the
    /// one iOS may ask about.
    static func links() -> String? {
        let board = UIPasteboard.general
        if let urls = board.urls, !urls.isEmpty { return urls.map(\.absoluteString).joined(separator: " ") }
        guard let text = board.string else { return nil }
        return links(in: text)
    }

    /// Web links and magnets in free text, so "see https://x.org/a.iso" yields only the link.
    static func links(in text: String) -> String? {
        var found: [String] = []
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        for match in detector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? [] {
            if let url = match.url, ["http", "https", "magnet"].contains(url.scheme?.lowercased() ?? "") {
                found.append(url.absoluteString)
            }
        }
        for word in text.split(whereSeparator: \.isWhitespace) where word.lowercased().hasPrefix("magnet:?") {
            if !found.contains(String(word)) { found.append(String(word)) }
        }
        return found.isEmpty ? nil : found.joined(separator: " ")
    }

    static func offered() {
        UserDefaults.standard.set(UIPasteboard.general.changeCount, forKey: offeredKey)
    }

    /// Ferry's own copy is never offered back to it as a new download.
    static func copy(_ url: URL) {
        UIPasteboard.general.url = url
        offered()
    }
}

struct AddSheet: View {
    let model: AppModel
    /// A link sent from another app, which takes the place of the clipboard.
    var incoming: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var link = ""
    @State private var checksum = ""
    @State private var probe: ProbeState = .empty
    /// The magnet made from a .torrent this link fetched; added in place of the link.
    @State private var fromTorrentFile: String?
    /// A torrent's files when Ferry has its .torrent, and the owner's choice of them.
    @State private var torrentFiles: [TorrentFile]?
    @State private var wantedFiles: [Bool]?
    /// Peers answered while a magnet's file list is fetched; nil when no fetch runs.
    @State private var peersSoFar: Int?
    /// Settings' choice to begin with; this torrent's own once changed here.
    @State private var share = Seeding.goal
    @State private var choosingFiles = false
    @State private var probing: Task<Void, Never>?

    enum ProbeState: Equatable {
        case empty, checking, ready(ProbeResult), notAFile, refused(String)
        /// A checked magnet link, or one made from a .torrent file: its name, when it carries
        /// one, and its info hash.
        case magnet(MagnetLink)
        /// No connection to check the link with; it can still wait in the queue, as several
        /// links pasted at once always could.
        case offline
        /// A web page, which yt-dlp is reading for a video (PLAN.md Phase 4b).
        case readingPage
        case media(MediaInfo)
    }

    /// The format picked for a video page; the first offered until the owner picks another.
    @State private var format: MediaInfo.Choice?

    @State private var showsChecksum = false
    @FocusState private var checksumFocused: Bool
    /// Harbour's floating sheet: half height over the queue, full height once the keyboard is
    /// up; at half height the keyboard left the key over the last row (2026-11-19).
    @State private var detent = PresentationDetent.medium
    /// The name the file is saved as: the server's until the owner edits it.
    @State private var saveAs = ""
    @State private var start = StartChoice.now
    /// The owner picked Start themselves, so a later size check does not change it.
    @State private var startChosen = false
    /// The same link already in the queue or finished, read once per link rather than per frame.
    @State private var existing: DownloadRecord?
    @State private var startTime = Date.now.addingTimeInterval(3600)

    /// Harbour frame 50. Tonight is after 01:00, when a phone on its charger is idle; the copy
    /// says "after", as iOS may start it a little later than the minute.
    enum StartChoice: CaseIterable, Identifiable {
        case now, tonight, room, later
        var id: Self { self }
        var title: String {
            switch self {
            case .now: "Now"
            case .tonight: "Tonight, after \(Format.clock(Calendar.current.date(bySettingHour: 1, minute: 0, second: 0, of: .now) ?? .now))"
            case .room: "When there is room"
            case .later: "Choose a time…"
            }
        }
    }

    private var startAfter: Date? {
        switch start {
        case .tonight: Calendar.current.nextDate(after: .now, matching: DateComponents(hour: 1, minute: 0), matchingPolicy: .nextTime)
        case .later: startTime
        case .now, .room: nil
        }
    }

    /// The file is larger than the room left, from the link check.
    private var doesNotFit: Bool {
        if case .ready(let result) = probe, let length = result.length, let free = model.freeSpace { return length > free }
        return false
    }

    /// Every link in what was pasted, for a paste of several at once. Split on any space, line
    /// break or comma; only http(s) and magnet count, the rest is the text around them.
    private var links: [String] {
        link.split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .map(String.init)
            .filter { word in
                guard let scheme = URL(string: word)?.scheme?.lowercased() else { return false }
                return scheme == "http" || scheme == "https" || scheme == "magnet"
            }
    }

    private var several: Bool { links.count > 1 }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    // One line, as Harbour draws it: the end of a link (its file name) is what tells
                    // links apart, so the field keeps the end in view.
                    TextField("Link", text: $link)
                        .font(.legible(.subheadline))
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .truncationMode(.head)
                        .listRowBackground(Palette.fill)
                    if link.isEmpty {
                        // Pastes without the system's paste prompt, so it stays while there is nothing in.
                        PasteButton(payloadType: URL.self) { urls in
                            if let url = urls.first { link = url.absoluteString }
                        }
                        .labelStyle(.titleAndIcon)
                    }
                } footer: {
                    status
                }
                .card()
                if several {
                    Section {
                        ForEach(Array(links.enumerated()), id: \.offset) { _, each in
                            // The file's name leads in ink; the site is the quieter fact.
                            LabeledContent {
                                Text(URL(string: each)?.host() ?? "").foregroundStyle(Palette.slate)
                            } label: {
                                Text(URL(string: each)?.lastPathComponent.removingPercentEncoding ?? each).foregroundStyle(Palette.ink)
                            }
                        }
                    } header: {
                        Text("\(links.count) links").sectionHeading()
                    } footer: {
                        Text("Each is checked when its turn comes, and any that fails waits under Needs attention.")
                    }
                    .card()
                } else if case .magnet(let magnet) = probe {
                    Section {
                        LabeledContent("Name", value: magnet.name.isEmpty ? "Known once it starts" : magnet.name)
                        // Enough of the hash to tell two links apart; the whole one is in the link.
                        LabeledContent("Info hash", value: String(magnet.infoHash.prefix(12)) + "…")
                            .font(.legible(.body).monospacedDigit())
                        if let files = torrentFiles {
                            filesRow(files)
                        } else if let peersSoFar {
                            LabeledContent("Files", value: peersSoFar == 0 ? "Looking for people sharing it" : "Asking · \(peersSoFar) \(peersSoFar == 1 ? "peer" : "peers") so far")
                                .monospacedDigit()
                        }
                        ChoiceRow(title: "Share after downloading", selection: $share, choices: Seeding.Goal.allCases, name: \.title)
                        // Only with Keep going on: iOS suspends Ferry soon after it leaves the
                        // screen, and a suspended Ferry starts nothing at its time (PLAN.md Phase 3b).
                        // No When there is room: a magnet's size is unknown until it starts.
                        if KeepAlive.enabled {
                            ChoiceRow(title: "Start", selection: Binding(get: { start }, set: { start = $0; startChosen = true }),
                                      choices: [.now, .tonight, .later], name: \.title)
                            if start == .later {
                                DatePicker("Start at", selection: $startTime, in: Date.now..., displayedComponents: [.date, .hourAndMinute])
                            }
                        } else {
                            LabeledContent("Start", value: StartChoice.now.title)
                        }
                    } footer: {
                        if KeepAlive.enabled {
                            if start != .now { Text("Ferry keeps running until then, which uses battery.") }
                        } else {
                            Text("To start a torrent later, turn on Keep going when iOS would stop in Settings.")
                        }
                    }
                    .card()
                    if let existing { alreadyNote(existing) }
                } else if case .media(let info) = probe {
                    Section {
                        Text(info.title ?? "Untitled video")
                            .font(.legible(.body, weight: .semibold))
                            .foregroundStyle(Palette.ink)
                        if let host = URL(string: link)?.host() { LabeledContent("From", value: host) }
                        if let duration = info.duration { LabeledContent("Length", value: Format.duration(duration)) }
                        ChoiceRow(title: "Format", selection: Binding(get: { format ?? info.choices[0] }, set: { format = $0 }),
                                  choices: info.choices, name: Self.formatName)
                    } footer: {
                        Text("Video and sound arrive apart and are joined on your \(UIDevice.current.localizedModel) when both are in.")
                    }
                    .card()
                    if let existing { alreadyNote(existing) }
                } else if case .ready(let result) = probe {
                    Section {
                        LabeledContent("Save as") {
                            HStack(spacing: 6) {
                                TextField("Name", text: $saveAs)
                                    .multilineTextAlignment(.trailing)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .submitLabel(.done)
                                // The one fact here the owner can change says so.
                                Image(systemName: "pencil")
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(Palette.slate)
                                    .accessibilityHidden(true)
                            }
                        }
                        .onAppear { if saveAs.isEmpty { saveAs = result.fileName } }
                        if let host = URL(string: link)?.host() { LabeledContent("From", value: host) }
                        LabeledContent("Size", value: result.length.map(Format.bytes) ?? "Unknown until it arrives")
                        if let length = result.length, let free = model.freeSpace, free >= length {
                            LabeledContent("Free after download", value: Format.bytes(free - length))
                        }
                        // One valid value is shown as fixed text (PLAN, Phase 3a): any other start
                        // would fail at once for want of room.
                        if doesNotFit {
                            LabeledContent("Start", value: StartChoice.room.title)
                        } else {
                            ChoiceRow(title: "Start", selection: Binding(get: { start }, set: { start = $0; startChosen = true }),
                                      choices: StartChoice.allCases, name: \.title)
                        }
                        if start == .later {
                            DatePicker("Start at", selection: $startTime, in: Date.now..., displayedComponents: [.date, .hourAndMinute])
                        }
                    }
                    .card()
                    if let existing { alreadyNote(existing) }
                    Section {
                        // Folded until asked for: Harbour's sheet is the facts and the key, and most
                        // links have no published checksum.
                        if showsChecksum || !checksum.isEmpty {
                            TextField("Checksum (SHA-256)", text: $checksum)
                                .font(.legible(.footnote).monospaced())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .focused($checksumFocused)
                        } else {
                            Button {
                                showsChecksum = true
                                checksumFocused = true
                            } label: {
                                Label("Add a checksum", systemImage: "checkmark.shield")
                                    .font(.legible(.subheadline))
                                    .foregroundStyle(Palette.slate)
                            }
                        }
                    } footer: {
                        if showsChecksum || !checksum.isEmpty {
                            Text("Paste the checksum the site publishes, and Ferry checks the file against it.")
                        }
                    }
                    .card()
                }
            }
            .factList()
            .scrollContentBackground(.hidden)
            .background(Palette.ground)
            .navigationTitle("New download")
            // A file list still being fetched is let go with the sheet.
            .onDisappear { probing?.cancel() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if probe == .notAFile, let page = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    // The check failed, so the key becomes what helps: the page, in the owner's browser.
                    Button("Open in browser", systemImage: "safari") { openURL(page) }
                        .buttonStyle(.primary)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 8)
                        .bottomBarBacking()
                } else {
                Button(action: download) {
                    // The cost sits beside the verb, quieter, as Harbour's key: "Download  2.3 GB".
                    Group {
                        if several {
                            Text("Download \(links.count)")
                        } else if let cost = downloadCost {
                            Text("\(verb)  \(Text(cost).fontWeight(.medium).foregroundStyle(Palette.onKey.opacity(0.62)))")
                        } else {
                            Text(verb)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .accessibilityLabel(several ? "Download \(links.count)" : downloadCost.map { "\(verb) \($0)" } ?? verb)
                .buttonStyle(.primary)
                .disabled(!canDownload)
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
                .bottomBarBacking()
                }
            }
            .onChange(of: link) { _, new in check(new) }
            // Frame 49: a file that does not fit is offered the wait, not a disabled key.
            .onChange(of: doesNotFit) { _, tooBig in if tooBig { start = .room } else if !startChosen { start = .now } }
            .onChange(of: incoming) { _, new in if let new { link = new } }
            .task {
                if let incoming {
                    link = incoming
                } else if link.isEmpty, await Clipboard.hasFreshLink(), let links = Clipboard.links() {
                    link = links
                }
                Clipboard.offered()
            }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            detent = .large
        }
    }

    @ViewBuilder private var status: some View {
        switch probe {
        case .empty: EmptyView()
        case .checking: Label("Asking the server about this link…", systemImage: "ellipsis").foregroundStyle(Palette.slate)
        case .ready(let result) where doesNotFit:
            Label("Not enough space: needs \(result.length.map(Format.bytes) ?? ""), \(model.freeSpace.map(Format.bytes) ?? "") free",
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(Palette.fault)
        case .ready(let result):
            Label(result.acceptsRanges ? "Link works · resumes if the connection drops" : "Link works · starts over if the connection drops", systemImage: "checkmark")
                .foregroundStyle(Palette.ok)
        case .notAFile:
            VStack(alignment: .leading, spacing: 4) {
                Label("This link opens a web page, not a file.", systemImage: "exclamationmark.triangle").foregroundStyle(Palette.fault)
                Text("Open it in your browser, find the download button, and copy that link instead.")
                    .foregroundStyle(Palette.slate)
            }
        case .refused(let why): Label(why, systemImage: "exclamationmark.triangle").foregroundStyle(Palette.fault)
        case .readingPage: Label("Looking for a video on this page…", systemImage: "ellipsis").foregroundStyle(Palette.slate)
        case .media:
            Label("Video page · Ferry fetches the video and its sound itself", systemImage: "checkmark")
                .foregroundStyle(Palette.ok)
        case .magnet:
            Label(fromTorrentFile != nil ? "Torrent file · the files come from other people sharing it"
                                         : "Magnet link · the files come from other people sharing it", systemImage: "checkmark")
                .foregroundStyle(Palette.ok)
        case .offline:
            Label("No connection to check this link. Add it now and it downloads when you are back online.", systemImage: "wifi.slash")
                .foregroundStyle(Palette.slate)
        }
    }

    /// "1080p · 288 MB": the size when the site says it.
    static func formatName(_ choice: MediaInfo.Choice) -> String {
        choice.bytes.map { "\(choice.label) · \(Format.bytes($0))" } ?? choice.label
    }

    /// What a page Ferry cannot fetch a video from says, and what to do instead.
    static func mediaFault(_ error: MediaProbeError) -> String {
        switch error {
        case .unsupported: "This link opens a web page, not a file."
        case .live: "This is a live stream, which Ferry cannot save. Try again once it has ended."
        case .playlist: "This link is a playlist. Open one video from it and copy that link."
        case .noFormat: "This video comes only in formats iPhone cannot play without converting them."
        case .failed(let reason): "Ferry could not read this page. \(reason)"
        }
    }

    /// "Download" starts it; any other Start puts it in the queue to wait (frame 50).
    private var verb: String { start == .now && probe != .offline ? "Download" : "Add to queue" }

    private var canDownload: Bool {
        if several { return true }
        if case .ready = probe { return true }
        if case .magnet = probe { return true }
        if case .media = probe { return true }
        return probe == .offline
    }

    private var downloadCost: String? {
        if case .ready(let result) = probe, let length = result.length { return Format.bytes(length) }
        if case .media(let info) = probe, let bytes = (format ?? info.choices[0]).bytes { return Format.bytes(bytes) }
        return nil
    }

    private func fetchFiles(_ magnet: String) {
        peersSoFar = 0
        probing = Task {
            let files = await model.fetchTorrentFiles(link: magnet) { count in
                Task { @MainActor in if peersSoFar != nil { peersSoFar = count } }
            }
            guard !Task.isCancelled else { return }
            peersSoFar = nil
            torrentFiles = files
        }
    }

    /// One file says its size; several open the chooser, which says how many are chosen.
    @ViewBuilder
    private func filesRow(_ files: [TorrentFile]) -> some View {
        let wanted = wantedFiles ?? files.map { _ in true }
        let bytes = zip(files, wanted).filter(\.1).reduce(Int64(0)) { $0 + $1.0.size }
        if files.count == 1 {
            LabeledContent("Size", value: Format.bytes(bytes))
        } else {
            Button {
                choosingFiles = true
            } label: {
                LabeledContent("Files") {
                    HStack(spacing: 6) {
                        Text("\(wanted.filter { $0 }.count) of \(files.count) · \(Format.bytes(bytes))").monospacedDigit()
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).accessibilityHidden(true)
                    }
                }
            }
            .foregroundStyle(Palette.ink)
            .accessibilityHint("Choose which files to download")
            .sheet(isPresented: $choosingFiles) {
                FileChooser(files: zip(files, wanted).map { TorrentFile(path: $0.path, size: $0.size, done: 0, wanted: $1) }) {
                    wantedFiles = $0
                }
            }
        }
    }

    private func check(_ text: String) {
        probing?.cancel()
        fromTorrentFile = nil
        torrentFiles = nil
        wantedFiles = nil
        peersSoFar = nil
        existing = several ? nil : model.existing(link: text)
        saveAs = ""
        if several { probe = .empty; return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() else { probe = .empty; return }
        if scheme == "magnet" {
            // Checked here, so a bad hash is refused in words before it reaches the queue.
            do {
                probe = .magnet(try TorrentSession.parse(magnet: trimmed))
                torrentFiles = model.torrentFiles(link: trimmed)
                // From peers while the sheet is open, so files can be chosen before it starts; Add
                // to queue works meanwhile. Not for one already here: libtorrent holds it once.
                if torrentFiles == nil, existing == nil { fetchFiles(trimmed) }
            } catch {
                probe = .refused("This magnet link is not valid: \(error). Copy it again from where you found it.")
            }
            return
        }
        guard scheme == "http" || scheme == "https", url.host() != nil else { probe = .empty; return }
        // Asking with no connection only fails; the queue already knows how to wait for one.
        if model.hold == .noConnection { probe = .offline; return }
        probe = .checking
        probing = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            do {
                // A .torrent is fetched and opened here, so the sheet shows what it holds.
                if url.pathExtension.lowercased() == "torrent" {
                    try await openTorrentFile(url, session: session)
                    return
                }
                let result = try await Probe.run(url, session: session)
                guard !Task.isCancelled else { return }
                if result.isTorrent {
                    try await openTorrentFile(url, session: session)
                    return
                }
                guard result.isWebPage else {
                    probe = .ready(result)
                    return
                }
                probe = .readingPage
                do {
                    let info = try await MediaProbe.probe(trimmed)
                    guard !Task.isCancelled else { return }
                    format = nil
                    probe = .media(info)
                } catch MediaProbeError.unsupported {
                    guard !Task.isCancelled else { return }
                    probe = .notAFile
                } catch let error as MediaProbeError {
                    guard !Task.isCancelled else { return }
                    probe = .refused(Self.mediaFault(error))
                }
            } catch let error as URLError where [.notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff].contains(error.code) {
                guard !Task.isCancelled else { return }
                probe = .offline
            } catch {
                guard !Task.isCancelled else { return }
                probe = .refused(Fault.linkCheck(error))
            }
        }
    }

    /// Checked against the whole store: only loaded Finished pages were, so a link in Up next or
    /// finished long ago was queued twice without a word. A torrent matches by its info hash.
    private func alreadyNote(_ existing: DownloadRecord) -> some View {
        Section {
            // The check's own description is "Selected"; the line is represented by its words.
            let already = existing.state == .completed
                ? "You already downloaded this, \(existing.finishedAt.map { Format.day($0) } ?? "earlier")"
                : "This link is already in your queue"
            Label(already, systemImage: existing.state == .completed ? "checkmark.circle.fill" : "arrow.down.circle")
                .accessibilityRepresentation { Text(already) }
                .foregroundStyle(Palette.slate)
        }
        .card()
    }

    /// Fetches a .torrent, capped at TorrentFiles.maxBytes, and opens it as a magnet.
    private func openTorrentFile(_ url: URL, session: URLSession) async throws {
        let (data, response) = try await session.data(from: url)
        guard !Task.isCancelled else { return }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw DownloadError.httpStatus(http.statusCode)
        }
        guard data.count <= TorrentFiles.maxBytes else {
            probe = .refused("That .torrent file is over 10 MB, larger than any real one.")
            return
        }
        let file = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).torrent")
        try data.write(to: file)
        // Best effort: a leftover in the temporary folder is cleared by the system.
        defer { try? FileManager.default.removeItem(at: file) }
        guard let magnet = model.admitTorrent(file) else {
            probe = .refused("This link is not a .torrent file Ferry can read.")
            model.notice = nil
            return
        }
        fromTorrentFile = magnet
        torrentFiles = model.torrentFiles(link: magnet)
        existing = model.existing(link: magnet)
        probe = (try? TorrentSession.parse(magnet: magnet)).map { .magnet($0) } ?? .refused("This link is not a .torrent file Ferry can read.")
    }

    private func download() {
        if several {
            let refused = model.addAll(links)
            if refused.isEmpty {
                dismiss()
            } else if refused.count == links.count {
                probe = .refused("Ferry could not add these links. Check that each starts with http or https.")
            } else {
                probe = .refused("Ferry could not add \(refused.count) of \(links.count) links. The others are in the queue.")
            }
            return
        }
        if case .media(let info) = probe {
            let choice = format ?? info.choices[0]
            do {
                // Named for the page's title; audio alone is an .m4a, the rest one .mp4.
                let title = FileName.fromTitle((info.title?.isEmpty ?? true) ? "Video" : info.title!)
                try model.add(link, sha256: nil, fileName: "\(title).\(choice.audioOnly ? "m4a" : "mp4")", mediaFormat: choice.id)
                dismiss()
            } catch {
                probe = .refused("Ferry could not add this link. \(error.localizedDescription)")
            }
            return
        }
        do {
            try model.add(fromTorrentFile ?? link, sha256: checksum, fileName: saveAs, startAfter: startAfter, waitsForRoom: start == .room,
                          wanted: wantedFiles, share: { if case .magnet = probe { share } else { nil } }())
            dismiss()
        } catch StoreError.invalidChecksum {
            probe = .refused("A checksum is 64 letters and numbers. Check the one you pasted.")
        } catch {
            probe = .refused("Ferry could not add this link. \(error.localizedDescription)")
        }
    }
}

/// Only settings whose feature exists appear; each later phase adds its own.
/// A row whose value is chosen from a menu, the same height and type as every other fact row:
/// the system menu picker set its value larger and padded its row taller (design review,
/// 2026-11-19). VoiceOver reads the name and the choice together.
struct ChoiceRow<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let choices: [Value]
    let name: (Value) -> String

    var body: some View {
        // The whole row opens the menu, as a system picker's does: with only the value as the
        // menu's button, a tap on the row's middle did nothing (2026-11-19).
        Menu {
            ForEach(choices, id: \.self) { choice in
                Button {
                    selection = choice
                } label: {
                    if choice == selection {
                        Label(name(choice), systemImage: "checkmark")
                    } else {
                        Text(name(choice))
                    }
                }
            }
        } label: {
            LabeledContent(title) {
                Label(name(selection), systemImage: "chevron.up.chevron.down")
                    .labelStyle(TrailingIcon())
                    .foregroundStyle(Palette.ink)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .font(.legible(.subheadline))
        .accessibilityLabel("\(title), \(name(selection))")
    }
}

struct SettingsSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("removeChoice") private var removeChoice = RemoveChoice.ask
    @AppStorage(DownloadsAtOnce.key) private var atOnce = DownloadsAtOnce.standard
    @AppStorage(SpeedLimit.key) private var speedLimit = 0
    @AppStorage(QueueRules.cellularKey) private var useCellular = true
    @AppStorage(Seeding.goalKey) private var seedGoal = Seeding.Goal.off
    @AppStorage(Seeding.cellularKey) private var seedOnCellular = false
    @AppStorage(ExtraTrackers.key) private var extraTrackers = false
    @AppStorage(KeepAlive.key) private var keepAlive = false
    @AppStorage(Notifier.finishedKey) private var notifyFinished = true
    @AppStorage(Notifier.attentionKey) private var notifyAttention = true
    @State private var notificationsDenied = false
    @State private var localNetworkRefused: Bool?
    @Environment(\.openURL) private var openSettingsURL
    @AppStorage(QueueRules.lowPowerKey) private var pauseInLowPower = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    StorageBar()
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                } header: {
                    Text("Storage").sectionHeading()
                }
                // Harbour frame 07: every group under a heading, at most one short note each.
                // Three notes in a row, one per control, read as one block with the next heading
                // (owner, 2026-11-19).
                Section {
                    SaveFolderRow()
                    Stepper(value: $atOnce, in: DownloadsAtOnce.range) {
                        LabeledContent("Downloads at once") {
                            Text("\(atOnce)").monospacedDigit().foregroundStyle(Palette.ink)
                        }
                    }
                    .onChange(of: atOnce) { model.downloadsAtOnceChanged() }
                    .font(.legible(.subheadline))
                    ChoiceRow(title: "Speed limit", selection: $speedLimit, choices: SpeedLimit.choices, name: SpeedLimit.title)
                } header: {
                    Text("Downloads").sectionHeading()
                } footer: {
                    Text("The rest wait in Up next. All of them share the speed limit.")
                }
                .card()
                Section {
                    Group {
                        Toggle("Use cellular data", isOn: $useCellular)
                            .onChange(of: useCellular) { model.queueRulesChanged() }
                        Toggle("Wait in Low Power Mode", isOn: $pauseInLowPower)
                            .onChange(of: pauseInLowPower) { model.queueRulesChanged() }
                    }
                    .font(.legible(.subheadline))
                    .tint(Palette.ok)
                } header: {
                    Text("Network and battery").sectionHeading()
                } footer: {
                    Text("Downloads waiting for Wi-Fi or for Low Power Mode to end carry on by themselves.")
                }
                .card()
                Section {
                    ChoiceRow(title: "Share after downloading", selection: $seedGoal, choices: Seeding.Goal.allCases, name: \.title)
                    if seedGoal != .off {
                        Toggle("Share on cellular", isOn: $seedOnCellular)
                            .onChange(of: seedOnCellular) { model.queueRulesChanged() }
                            .font(.legible(.subheadline))
                            .tint(Palette.ok)
                    }
                    Toggle("Extra trackers", isOn: $extraTrackers)
                        .onChange(of: extraTrackers) { Task { await ExtraTrackers.refresh() } }
                        .font(.legible(.subheadline))
                        .tint(Palette.ok)
                    Toggle("Keep going when iOS would stop", isOn: $keepAlive)
                        .font(.legible(.subheadline))
                        .tint(Palette.ok)
                    if localNetworkRefused == true {
                        // Refused, torrents still download over the internet; only nearby peers
                        // and opening a port on the router are lost.
                        Button {
                            openSettingsURL(URL(string: UIApplication.openSettingsURLString)!)
                        } label: {
                            LabeledContent("Local network", value: "Off, allow in Settings")
                        }
                        .foregroundStyle(Palette.ink)
                        .font(.legible(.subheadline))
                    }
                } header: {
                    Text("Torrents").sectionHeading()
                } footer: {
                    Text("A finished torrent is shared from where it was saved, so others can download it too. iOS stops torrents soon after you leave Ferry; Keep going plays silence so they carry on, which uses more battery. Extra trackers adds a public list of trackers, fetched once a day from github.com/ngosang/trackerslist, to help find people sharing a torrent.")
                }
                .card()
                Section {
                    Toggle("When a download finishes", isOn: $notifyFinished)
                        .font(.legible(.subheadline))
                        .tint(Palette.ok)
                        .disabled(notificationsDenied)
                    Toggle("When one needs attention", isOn: $notifyAttention)
                        .font(.legible(.subheadline))
                        .tint(Palette.ok)
                        .disabled(notificationsDenied)
                    if notificationsDenied {
                        // Refused in iOS, the switches cannot help; iOS's own page can.
                        Button {
                            openSettingsURL(URL(string: UIApplication.openSettingsURLString)!)
                        } label: {
                            LabeledContent("Notifications", value: "Off, allow in Settings")
                        }
                        .foregroundStyle(Palette.ink)
                        .font(.legible(.subheadline))
                    }
                } header: {
                    Text("Notifications").sectionHeading()
                } footer: {
                    Text("When a download finishes also covers one that waited for room and has started. Nothing is sent while Ferry is open; the list already says it.")
                }
                .card()
                Section {
                    ChoiceRow(title: "When you remove a download", selection: $removeChoice, choices: RemoveChoice.allCases, name: \.title)
                } header: {
                    Text("Removing").sectionHeading()
                }
                .card()
                Section {
                    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
                    NavigationLink { AboutView() } label: {
                        LabeledContent("About Ferry", value: version)
                    }
                    .accessibilityLabel("About Ferry")
                    .accessibilityValue(version)
                }
                .card()
            }
            .factList()
            // Room between a group's note and the next heading, so each group reads on its own.
            .listSectionSpacing(28)
            .scrollContentBackground(.hidden)
            .background(Palette.ground)
            .task { localNetworkRefused = await LocalNetwork.refused() }
            .task {
                notificationsDenied = UserDefaults.standard.bool(forKey: "ferryPretendNotificationsDenied")
                    ? true : await model.runner?.notifier.denied() ?? false
            }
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
                    Lockup().frame(height: 44)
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
                NavigationLink {
                    LicencesView()
                } label: {
                    Text("Open-source licences").font(.legible(.subheadline)).foregroundStyle(Palette.ink)
                }
            }
            .card()
        }
        .factList()
        .scrollContentBackground(.hidden)
        .background(Palette.ground)
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Every open-source part Ferry ships, each with its licence word for word from the version it
/// pins, since most ask for the notice in every copy. The texts are App/Licences; replace one
/// when its pin moves.
struct LicencesView: View {
    struct Part: Identifiable {
        let name: String
        let licence: String
        let file: String
        var id: String { file }
    }

    static let parts = [
        Part(name: "GRDB.swift 7.12.0", licence: "MIT", file: "GRDB"),
        Part(name: "libtorrent 2.0.15", licence: "BSD-3-Clause", file: "libtorrent"),
        Part(name: "Boost 1.92.0", licence: "BSL-1.0", file: "Boost"),
        Part(name: "OpenSSL 3.5.9", licence: "Apache-2.0", file: "OpenSSL"),
        Part(name: "CPython 3.14.10", licence: "PSF-2.0", file: "CPython"),
        Part(name: "yt-dlp 2026.11.23", licence: "Unlicense", file: "yt-dlp"),
        Part(name: "yt-dlp-ejs 0.8.0", licence: "Unlicense, MIT and ISC", file: "yt-dlp-ejs"),
        Part(name: "certifi 2026.10.23", licence: "MPL-2.0", file: "certifi"),
        Part(name: "libffi 3.4.7", licence: "MIT", file: "libffi"),
        Part(name: "bzip2 1.0.8", licence: "BSD-style (bzip2's own)", file: "bzip2"),
        Part(name: "XZ Utils 5.6.4", licence: "0BSD", file: "XZ"),
        Part(name: "mpdecimal 4.0.0", licence: "BSD-2-Clause", file: "mpdecimal"),
        Part(name: "Zstandard 1.5.7", licence: "BSD-3-Clause", file: "Zstandard"),
    ]

    var body: some View {
        Form {
            Section {
                ForEach(Self.parts) { part in
                    NavigationLink {
                        LicenceText(part: part)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(part.name).font(.legible(.subheadline, weight: .medium)).foregroundStyle(Palette.ink)
                            Text(part.licence).font(.legible(.footnote)).foregroundStyle(Palette.slate)
                        }
                    }
                }
            }
            .card()
        }
        .factList()
        .scrollContentBackground(.hidden)
        .background(Palette.ground)
        .navigationTitle("Open-source licences")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct LicenceText: View {
    let part: LicencesView.Part

    private var text: String {
        // Built into the app; missing only from a broken build, which says so.
        Bundle.main.url(forResource: part.file, withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            ?? "The licence text is missing from this build."
    }

    var body: some View {
        ScrollView {
            Text(text)
                .font(.legible(.footnote))
                .foregroundStyle(Palette.ink)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
        }
        .background(Palette.ground)
        .navigationTitle(part.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Five seconds to take a removal back, above the tab bar.
struct UndoBar: View {
    let model: AppModel

    var body: some View {
        if let pending = model.pendingRemoval {
            // Harbour's ink pill: the one dark object on the screen, so the way back is easy to find.
            HStack {
                Text(pending.title).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(Palette.onKey)
                Spacer()
                Button("Undo") { model.undoRemoval() }
                    .fontWeight(.semibold)
                    .foregroundStyle(Palette.onKey)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .font(.legible(.subheadline))
            .padding(.leading, 18)
            .padding(.trailing, 8)
            .frame(minHeight: 52)
            .background(Capsule().fill(Palette.key))
            .padding(.horizontal, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// Harbour's storage bar: what Ferry holds, everything else on the device, and what is free,
/// measured on disk rather than added up from the list, so kept and partial files count.
/// Tapping Ferry opens its folder in Files.
/// What Settings says about room: free space leads, since it decides whether a download fits;
/// Ferry's own size follows and opens its folder. One slim line shows how full the device is,
/// with Ferry's share at its start. It replaced a copy of iPhone Storage's segmented bar, whose
/// largest part was everything else on the device (owner, 2026-11-19).
struct StorageBar: View {
    private struct Usage { var ferry: Int64; var total: Int64; var free: Int64 }
    @State private var usage: Usage?
    @State private var showsFolder = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(usage.map { Format.bytes($0.free) } ?? "–")
                        .font(.legible(.title2, weight: .semibold))
                        .foregroundStyle(Palette.ink)
                    Text("free on this \(UIDevice.current.localizedModel)")
                        .font(.legible(.footnote))
                        .foregroundStyle(Palette.slate)
                }
                .accessibilityElement(children: .combine)
                Spacer()
                Button { showsFolder = true } label: {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(usage.map { Format.bytes($0.ferry) } ?? "–")
                            .font(.legible(.title2, weight: .semibold))
                            .foregroundStyle(Palette.ink)
                        Label("in Ferry", systemImage: "folder")
                            .labelStyle(TrailingIcon())
                            .font(.legible(.footnote))
                            .foregroundStyle(Palette.slate)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(usage.map { "Ferry uses \(Format.bytes($0.ferry))" } ?? "Measuring")
                .accessibilityHint("Shows Ferry's folder")
            }
            .monospacedDigit()
            GeometryReader { proxy in
                let u = usage ?? Usage(ferry: 0, total: 1, free: 1)
                let total = Double(max(1, u.total))
                let used = proxy.size.width * Double(max(0, u.total - u.free)) / total
                let ferry = min(used, max(4, proxy.size.width * Double(u.ferry) / total))
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.fill)
                    Capsule().fill(Palette.mist).frame(width: used)
                    Capsule().fill(Palette.signal).frame(width: ferry)
                }
            }
            .frame(height: 4)
            .accessibilityHidden(true)
            // Harbour frame 07's key: the bar alone did not say what its fill measured (design
            // review, 2026-11-19). The figures are above it, so the key names only the parts.
            HStack(spacing: 14) {
                key("Ferry", Palette.signal)
                key("Everything else", Palette.mist)
                key("Free", Palette.fill)
            }
            .font(.legible(.caption1))
            .foregroundStyle(Palette.slate)
            .accessibilityHidden(true)
        }
        .padding(.top, 4)
        // The list clips each section to its rounded corner even with a clear card; the key's
        // first dot sat in that corner and lost its left edge (2026-11-19).
        .padding(.bottom, 14)
        .task { usage = await Self.measure() }
        .ferryFolder(isPresented: $showsFolder)
    }

    private func key(_ name: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
                .overlay {
                    // Free is the track's own colour, so it needs an edge to be seen.
                    if color == Palette.fill { Circle().strokeBorder(Palette.rule, lineWidth: 1) }
                }
            Text(name)
        }
    }

    private nonisolated static func folderSize(_ folder: URL, keys: Set<URLResourceKey>) -> Int64 {
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var bytes: Int64 = 0
        while let file = walk.nextObject() as? URL {
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            bytes += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return bytes
    }

    private static func measure() async -> Usage {
        let folders = [URL.documentsDirectory, BackgroundRunner.partials]
        return await Task.detached(priority: .userInitiated) {
            var ferry: Int64 = 0
            let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isRegularFileKey]
            for folder in folders {
                ferry += folderSize(folder, keys: keys)
            }
            let volume = try? URL.documentsDirectory.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
            let total = Int64(volume?.volumeTotalCapacity ?? 0)
            let free = volume?.volumeAvailableCapacityForImportantUsage ?? 0
            return Usage(ferry: ferry, total: total, free: free)
        }.value
    }
}
