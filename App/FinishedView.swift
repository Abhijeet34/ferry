import FerryKit
import SwiftUI

/// Finished as Harbour frame 06 draws it: today's files in full, and older days folded into
/// Yesterday, Last week and Older, each opening its own list. Long content never becomes one
/// long scroll (PLAN, Phase 2).
struct FinishedView: View {
    let model: AppModel
    @Binding var settings: Bool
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
            if !shown.isEmpty {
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
            ToolbarItem(placement: .topBarLeading) {
                Button("Settings", systemImage: "gearshape") { settings = true }
            }
        }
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
