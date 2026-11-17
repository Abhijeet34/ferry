import FerryKit
import SwiftUI
import UIKit

@main
struct FerryApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var phase
    @State private var model = AppModel.shared

    var body: some Scene {
        WindowGroup {
            DownloadsView(model: model)
        }
        .onChange(of: phase) { _, newPhase in
            // BackgroundRunner decides when the store is suspended; see updateSuspension().
            if newPhase == .active {
                model.reload()
                // Takes back a handed-off download and resumes anything queued.
                model.runner?.start()
            }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        AppModel.shared.runner?.note("launch state=\(application.applicationState.rawValue)")
        AppModel.shared.runner?.applyLaunchArguments()
        return true
    }

    /// The system relaunched the app for the hand-off session; the runner's RangeHandoff has
    /// already recreated it, and calls this once every event is handled.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == RangeHandoff.identifier, let runner = AppModel.shared.runner else {
            completionHandler()
            return
        }
        runner.note("session-events \(identifier)")
        nonisolated(unsafe) let completion = completionHandler
        runner.handleSessionEvents { DispatchQueue.main.async { completion() } }
    }
}

@MainActor
@Observable
final class AppModel {
    static let appGroup = "group.com.halderworks.ferry"
    static let shared = AppModel()

    private(set) var downloads: [DownloadRecord] = []
    private(set) var failure: String?
    @ObservationIgnored let runner: BackgroundRunner?
    @ObservationIgnored private let store: Store?

    private init() {
        do {
            let store = try Store.appGroup(Self.appGroup)
            self.store = store
            runner = BackgroundRunner(store: store, directory: URL.documentsDirectory)
        } catch {
            store = nil
            runner = nil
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
