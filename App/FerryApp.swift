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
        // The model read the store before the arguments reset or seeded it; the first frame
        // must show what they left, or search comes and goes during launch.
        AppModel.shared.refresh()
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
    @State private var tab = AppTab.queue
    @State private var searchText = ""
    @State private var searchTokens: [FilterToken] = []
    /// A link another app sent; the Add sheet checks it and the owner decides.
    @State private var incoming: String?
    @AppStorage(SaveFolder.askedKey) private var askedSaveFolder = false

    /// With fewer than two downloads there is nothing to search, so no search button.
    private var canSearch: Bool { model.queue.count + model.finished.count >= 2 }

    var body: some View {
        Group {
            if let failure = model.failure {
                ContentUnavailableView("Ferry could not start", systemImage: "exclamationmark.triangle", description: Text(failure))
            } else {
                // On the TabView: on iOS 27 only this sets the search button apart and docks its
                // field at the bottom, as Harbour draws it (measured on the iPhone 17 simulator,
                // iOS 27.2). Only while there is something to search: with the search tab hidden
                // iOS docks the field on the Queue instead (measured 2026-11-18). The two branches
                // are two views, so the TabView is rebuilt when search comes or goes, which also
                // stops the field lingering on the Queue after the tab appears.
                if canSearch {
                    tabs
                        .searchable(text: $searchText, tokens: $searchTokens, prompt: "Name or site") { token in
                            Text(token.title)
                        }
                        .tabViewSearchActivation(.searchTabSelection)
                        // Names and hosts are lower case far more often than not.
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } else {
                    tabs
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if model.failure == nil { UndoBar(model: model).padding(.bottom, 60) }
        }
        .motion(Motion.state, value: model.pendingRemoval?.ids)
        .sheet(isPresented: $adding, onDismiss: { incoming = nil }) {
            AddSheet(model: model, incoming: incoming)
        }
        // Nothing is queued without the owner: the link lands in the Add sheet, which checks it
        // and offers Download, and Store.add stays the only gate (AGENTS.md).
        .onOpenURL { url in
            guard let link = Self.link(from: url) else { return }
            settings = false
            incoming = link
            if askedSaveFolder { adding = true }
        }
        .sheet(isPresented: $settings) { SettingsSheet(model: model) }
        // Asked once, on first launch; a link that arrived meanwhile opens once it is answered.
        .sheet(isPresented: Binding(get: { !askedSaveFolder && model.failure == nil }, set: { _ in })) {
            SaveFolderQuestion {
                askedSaveFolder = true
                if incoming != nil { adding = true }
            }
        }
        .removeConfirmation(model: model)
        // The arrival moment: one success haptic when a download finishes, nothing louder.
        .sensoryFeedback(.success, trigger: model.arrivals)
        // On the root, so toolbars, sheets and dialogs take Ferry's ink rather than system blue:
        // white glyphs in dark, as Harbour draws them. A link that should read as one asks for
        // Palette.tint itself.
        .tint(Palette.ink)
        .alert("Something went wrong", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.notice ?? "")
        }
    }

    /// The link inside an opened URL: a magnet as it is, or `ferry://add?url=<link>` from a
    /// Shortcut or bookmarklet. Anything else is not a download.
    static func link(from url: URL) -> String? {
        switch url.scheme?.lowercased() {
        case "magnet": return url.absoluteString
        case "ferry":
            guard url.host() == "add" else { return nil }
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "url" }?.value
        default: return nil
        }
    }

    private var tabs: some View {
        TabView(selection: $tab) {
            Tab(value: AppTab.queue) {
                stack { QueueView(model: model, adding: $adding, settings: $settings, showFinished: { tab = .finished }) }
            } label: {
                Label { Text("Queue") } icon: { Self.outline("arrow.down.circle") }
            }
            // Downloads still to come; a failed one waits on the owner, not on Ferry.
            .badge(model.queue.filter { $0.state != .failed }.count)
            Tab(value: AppTab.finished) {
                stack { FinishedView(model: model, settings: $settings) }
            } label: {
                Label { Text("Finished") } icon: { Self.outline("checkmark.circle") }
            }
            // With fewer than two downloads there is nothing to search, so no button. Hidden
            // rather than left out: an `if` here stops iOS setting the search button apart.
            Tab(value: AppTab.search, role: .search) {
                stack { SearchView(model: model, text: $searchText, tokens: $searchTokens) }
            }
            .hidden(!canSearch)
        }
    }

    /// Harbour's tab icons are outlines. The tab bar swaps any symbol for its filled form while
    /// the TabView is not searchable, `symbolVariants` and UIKit symbols alike (iOS 27.2, measured
    /// 2026-11-18), so the outline goes in as a template bitmap it cannot swap.
    private static func outline(_ name: String) -> Image {
        let config = UIImage.SymbolConfiguration(pointSize: 17, weight: .regular, scale: .large)
        guard let symbol = UIImage(systemName: name, withConfiguration: config) else { return Image(systemName: name) }
        let bitmap = UIGraphicsImageRenderer(size: symbol.size).image { _ in symbol.draw(at: .zero) }
        return Image(uiImage: bitmap.withRenderingMode(.alwaysTemplate))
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
    /// The words being searched for, so a row can set the match in ink.
    @Entry var searchMatch: String = ""
    /// Set on a list pushed over a tab's own, such as Show all or a Finished fold.
    @Entry var listIsPushed = false
}

/// A List bound to the tab's selection, so a row opens its detail beside the list when there
/// is room and pushes it when there is not.
struct SelectableList<Content: View>: View {
    @Environment(\.downloadSelection) private var selection
    @Environment(\.downloadPicks) private var picks
    @Environment(\.listIsPushed) private var pushed
    @Environment(\.horizontalSizeClass) private var width
    @ViewBuilder let content: Content

    var body: some View {
        // One List whether picking or not: swapping in another List while picking brought the
        // TabView's search field onto Finished (iOS 27.2, measured 2026-11-18).
        // The selection fill takes the tint; ink there would hide the row's ink name.
        // On a phone the split view acts on the selection only from the tab's root list, so a
        // pushed list's rows push their detail themselves (see DownloadRow). Side by side, the
        // selection fills the detail column from any list.
        List(selection: picks != nil ? .constant(nil) : pushed && width == .compact ? nil : selection) { content }
            .tint(Palette.selected)
            // A calm, even backing under the tab bar, as Instagram keeps its bar: with the soft
            // edge, rows refracted through the glass in big ripples as they scrolled (owner,
            // 2026-11-19).
            .scrollEdgeEffectStyle(.hard, for: .bottom)
    }
}

enum AppTab: Hashable {
    case queue, finished, search
}
