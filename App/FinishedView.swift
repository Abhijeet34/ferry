import FerryKit
import SwiftUI

/// Finished as Harbour frame 06 draws it: today's files in full, and older days folded into
/// Yesterday, Last week and Older, each opening its own list. Long content never becomes one
/// long scroll (PLAN, Phase 2).
struct FinishedView: View {
    let model: AppModel
    @Binding var settings: Bool
    /// Owned by the root, which hides the tab bar while the selection bar takes its edge.
    @Binding var selecting: Bool
    @State private var picks: Set<Int64?> = []
    @State private var folds: [Fold] = []

    struct Fold: Identifiable, Equatable {
        let title: String
        let period: Range<Date>
        var count = 0
        var bytes: Int64 = 0
        var id: String { title }
    }

    /// Today's rows: the newest pages start with them.
    private var today: [DownloadRecord] {
        Array(model.finished.prefix { Calendar.current.isDateInToday($0.finishedAt ?? $0.updatedAt) })
    }

    var body: some View {
        let today = today
        let shown = folds.filter { $0.count > 0 }
        SelectableList {
            if !today.isEmpty {
                Section {
                    ForEach(today) { record in
                        DownloadRow(record: record, model: model)
                            .onAppear {
                                // More than a page finished today: read on while the last row shows.
                                if record.id == today.last?.id, today.count == model.finished.count { model.loadMoreFinished() }
                            }
                    }
                } header: {
                    SectionHeader(title: "Today", count: Summary.count(today))
                }
                .card()
            }
            // While picking, only today's files show: each fold has its own Select.
            if !shown.isEmpty, !selecting {
                Section {
                    ForEach(shown) { fold in
                        NavigationLink {
                            FinishedHistory(title: fold.title, period: fold.period, model: model)
                                .environment(\.listIsPushed, true)
                        } label: {
                            // Secondary, as frame 06 sets them, so a fold never reads as a file.
                            LabeledContent(fold.title) {
                                Text(Summary.text(count: fold.count, bytes: fold.bytes))
                                    .monospacedDigit()
                            }
                            .font(.legible(.body))
                            .foregroundStyle(Palette.slate)
                        }
                        .frame(minHeight: 44)
                    }
                } header: {
                    SectionHeader(title: "Earlier", count: "")
                }
                .card()
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Palette.ground)
        .overlay {
            if today.isEmpty, shown.isEmpty, model.finishedComplete {
                ContentUnavailableView("Nothing finished yet", systemImage: "checkmark.circle", description: Text("Files you download appear here when they arrive."))
            }
        }
        .navigationTitle("Finished")
        .toolbar {
            if !selecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Settings", systemImage: "gearshape") { settings = true }
                }
            }
        }
        .finishedSelection(rows: today, model: model, selecting: $selecting, picks: $picks)
        // Again when a download lands or is removed, and when the day turns over.
        .task(id: "\(model.finished.count) \(model.finished.first?.id ?? 0) \(model.removals) \(Calendar.current.startOfDay(for: .now))") {
            folds = Self.folds(now: .now).map { fold in
                var fold = fold
                (fold.count, fold.bytes) = model.finishedTotals(in: fold.period)
                return fold
            }
        }
    }

    static func folds(now: Date, calendar: Calendar = .current) -> [Fold] {
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let week = calendar.date(byAdding: .day, value: -7, to: today) ?? yesterday
        return [
            Fold(title: "Yesterday", period: yesterday..<today),
            Fold(title: "Previous 7 days", period: week..<yesterday),
            Fold(title: "Older", period: .distantPast..<week),
        ]
    }
}

extension View {
    /// Select for a list of finished files, the same on Finished and in each of its folds.
    func finishedSelection(rows: [DownloadRecord], model: AppModel, selecting: Binding<Bool>, picks: Binding<Set<Int64?>>) -> some View {
        modifier(FinishedSelection(rows: rows, model: model, selecting: selecting, picks: picks))
    }
}

/// Select all or Deselect all, Done, and Share and Remove for what is picked as round glass keys
/// with its count and size between them (Harbour frame 26).
private struct FinishedSelection: ViewModifier {
    let rows: [DownloadRecord]
    let model: AppModel
    @Binding var selecting: Bool
    @Binding var picks: Set<Int64?>
    @State private var confirmingRemove = false
    @AppStorage("removeChoice") private var removeChoice = RemoveChoice.ask

    /// The picks still listed: one removed elsewhere while picking drops out.
    private var picked: [DownloadRecord] { rows.filter { picks.contains($0.id) } }

    func body(content: Content) -> some View {
        content
            .environment(\.downloadPicks, selecting ? $picks : nil)
            .toolbar {
                if selecting {
                    ToolbarItem(placement: .topBarLeading) {
                        let all = picked.count == rows.count
                        Button(all ? "Deselect all" : "Select all") { picks = all ? [] : Set(rows.map(\.id)) }
                    }
                }
                if selecting || !rows.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(selecting ? "Done" : "Select") {
                            selecting.toggle()
                            picks = []
                        }
                    }
                }
            }
            .navigationBarBackButtonHidden(selecting)
            .safeAreaInset(edge: .bottom) {
                if selecting { bar }
            }
            // Nothing left to pick, after removing the last ones here or elsewhere.
            .onChange(of: rows.isEmpty) { _, empty in
                if empty {
                    selecting = false
                    picks = []
                }
            }
            .confirmSheet(
                picked.count == 1 ? "Remove 1 download?" : "Remove \(picked.count) downloads?",
                isPresented: $confirmingRemove,
                message: "Deleted files skip Recently Deleted. You can undo for a few seconds.",
                footnote: "Change what Remove does in Settings.",
                choices: [ConfirmChoice(title: "Remove and delete files", role: .destructive) { remove(deleteFile: true) },
                          ConfirmChoice(title: "Remove from list, keep files") { remove(deleteFile: false) }]
            )
    }

    private var bar: some View {
        let picked = picked
        let urls = picked.compactMap(model.fileURL)
        return HStack(spacing: 10) {
            ShareLink(items: urls) { RoundKey(systemImage: "square.and.arrow.up") }
                .roundKeyStyle()
                .accessibilityLabel("Share \(urls.count)")
                .disabled(urls.isEmpty)
            Text(picked.isEmpty ? "Select files" : Summary.count(picked))
                .font(.legible(.subheadline))
                .foregroundStyle(Palette.slate)
                .monospacedDigit()
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            Button(role: .destructive) {
                switch removeChoice {
                case .ask: confirmingRemove = true
                case .keepFile: remove(deleteFile: false)
                case .deleteFile: remove(deleteFile: true)
                }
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

    private func remove(deleteFile: Bool) {
        model.remove(picked.compactMap(\.id), deleteFile: deleteFile)
        picks = []
        selecting = false
    }
}
