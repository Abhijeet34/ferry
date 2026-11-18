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
            RootView(model: model)
        }
        .onChange(of: phase) { _, newPhase in
            // BackgroundRunner decides when the store is suspended; see updateSuspension().
            if newPhase == .active {
                model.refresh()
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

/// Queue, Finished and Search as tabs; one stack per tab so a row opens its detail in place.
struct RootView: View {
    let model: AppModel
    @State private var adding = false
    @State private var settings = false

    var body: some View {
        Group {
            if let failure = model.failure {
                ContentUnavailableView("Ferry could not start", systemImage: "exclamationmark.triangle", description: Text(failure))
            } else {
                TabView {
                    Tab("Queue", systemImage: "arrow.down.circle") {
                        stack { QueueView(model: model, adding: $adding, settings: $settings) }
                    }
                    Tab("Finished", systemImage: "checkmark.circle") {
                        stack { FinishedView(model: model) }
                    }
                    Tab(role: .search) {
                        stack { SearchView(model: model) }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    UndoBar(model: model).padding(.bottom, 60)
                }
                .animation(.default, value: model.pendingRemoval?.ids)
            }
        }
        .sheet(isPresented: $adding) { AddSheet(model: model) }
        .sheet(isPresented: $settings) { SettingsSheet(model: model) }
        .removeConfirmation(model: model)
        // The arrival moment: one success haptic when a download finishes, nothing louder.
        .sensoryFeedback(.success, trigger: model.arrivals)
        // On the root, so sheets and dialogs take Ferry's ink rather than system blue.
        .tint(Palette.tint)
        .alert("Something went wrong", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.notice ?? "")
        }
    }

    private func stack(@ViewBuilder _ content: () -> some View) -> some View {
        ListDetail(model: model, list: content())
    }
}

/// A tab's list and the selected download's detail: side by side when there is room (an
/// unfolded foldable, an iPad), one stack when there is not. The selection outlives the change,
/// so folding keeps the open download.
struct ListDetail<Content: View>: View {
    let model: AppModel
    let list: Content
    @State private var selection: Int64?

    var body: some View {
        NavigationSplitView {
            NavigationStack {
                list.environment(\.downloadSelection, $selection)
            }
        } detail: {
            NavigationStack {
                if let selection {
                    DetailView(id: selection, model: model).id(selection)
                } else {
                    ContentUnavailableView("No download selected", systemImage: "arrow.down.circle", description: Text("Choose one from the list."))
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: model.pendingRemoval?.ids) { _, removing in
            if let selection, removing?.contains(selection) == true { self.selection = nil }
        }
    }
}

extension EnvironmentValues {
    /// The tab's selected download; a row's NavigationLink(value:) sets it inside a SelectableList.
    @Entry var downloadSelection: Binding<Int64?> = .constant(nil)
    /// Set while a list is in Select mode; rows then toggle in this set instead of opening.
    @Entry var downloadPicks: Binding<Set<Int64?>>? = nil
}

/// A List bound to the tab's selection, so a row opens its detail beside the list when there
/// is room and pushes it when there is not.
struct SelectableList<Content: View>: View {
    @Environment(\.downloadSelection) private var selection
    @Environment(\.downloadPicks) private var picks
    @ViewBuilder let content: Content

    var body: some View {
        if let picks {
            List(selection: picks) { content }
                .environment(\.editMode, .constant(.active))
        } else {
            // The selection fill takes the tint; ink there would hide the row's ink name.
            List(selection: selection) { content }
                .tint(Palette.selected)
        }
    }
}
