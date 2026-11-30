import FerryTorrent
import SwiftUI

/// A torrent's trackers, its own tiers first, each with how it last answered and when it is asked
/// again, so a dead one in a list reads as not answering while the rest work.
struct TrackersView: View {
    let id: Int64
    let model: AppModel
    @State private var trackers: [TrackerInfo] = []

    var body: some View {
        List {
            Section {
                ForEach(trackers, id: \.url) { tracker in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(URL(string: tracker.url)?.host() ?? tracker.url)
                            .font(.legible(.body))
                            .foregroundStyle(Palette.ink)
                        Label(status(tracker), systemImage: icon(tracker))
                            .font(.legible(.footnote))
                            .foregroundStyle(tracker.state == .notAnswering ? Palette.fault : Palette.slate)
                    }
                    .frame(minHeight: 44, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
            } footer: {
                Text("Trackers from the extra list are asked after the torrent's own.")
            }
            .card()
        }
        .listStyle(.insetGrouped)
        .background(Palette.ground)
        .navigationTitle("Trackers")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // Again every few seconds while on screen: answers arrive as the trackers are asked.
            while !Task.isCancelled {
                trackers = (await model.trackers(id) ?? []).sorted { ($0.tier, $0.url) < ($1.tier, $1.url) }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func status(_ tracker: TrackerInfo) -> String {
        let next = tracker.nextAnnounce.map { " · asked again in \(Format.duration(Double($0)))" } ?? ""
        switch tracker.state {
        case .answered: return "Answering\(next)"
        case .asking: return "Asking now"
        case .notAskedYet: return "Not asked yet"
        // libtorrent's own reason ("skipping tracker announce") means nothing on a phone.
        case .notAnswering: return "Not answering\(next)"
        }
    }

    private func icon(_ tracker: TrackerInfo) -> String {
        switch tracker.state {
        case .answered: "checkmark.circle"
        case .asking: "arrow.triangle.2.circlepath"
        case .notAskedYet: "circle.dashed"
        case .notAnswering: "exclamationmark.triangle"
        }
    }
}
