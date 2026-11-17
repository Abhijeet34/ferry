import FerryKit
import SwiftUI

@main
struct FerryApp: App {
    @Environment(\.scenePhase) private var phase
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            DownloadsView(model: model)
        }
        .onChange(of: phase) { _, newPhase in
            Store.setSuspended(newPhase == .background)
            if newPhase == .active { model.reload() }
        }
    }
}

@MainActor
@Observable
final class AppModel {
    static let appGroup = "group.com.halderworks.ferry"

    private(set) var downloads: [DownloadRecord] = []
    private(set) var failure: String?
    @ObservationIgnored private let store: Store?

    init() {
        do {
            store = try Store.appGroup(Self.appGroup)
        } catch {
            store = nil
            failure = "Could not open the download store: \(error)"
        }
        reload()
    }

    func reload() {
        guard let store else { return }
        do {
            downloads = try store.downloads()
        } catch {
            failure = "Could not read downloads: \(error)"
        }
    }
}

struct DownloadsView: View {
    let model: AppModel

    var body: some View {
        NavigationStack {
            Group {
                if let failure = model.failure {
                    ContentUnavailableView("Store unavailable", systemImage: "exclamationmark.triangle", description: Text(failure))
                } else if model.downloads.isEmpty {
                    ContentUnavailableView("No downloads", systemImage: "arrow.down.circle", description: Text("Downloads you add appear here."))
                } else {
                    List(model.downloads) { download in
                        VStack(alignment: .leading) {
                            Text(download.fileName ?? download.url).lineLimit(1)
                            Text(download.state.rawValue.capitalized).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Ferry")
        }
    }
}
