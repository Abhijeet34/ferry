import FerryKit
import SwiftUI
import UIKit

@main
struct FerryApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var phase
    @State private var model = AppModel.shared

    init() {
        // Large titles in Ferry's ink, as every other heading; the system's were pure black.
        let ink = UIColor(Palette.ink)
        UINavigationBar.appearance().largeTitleTextAttributes = [.foregroundColor: ink]
        UINavigationBar.appearance().titleTextAttributes = [.foregroundColor: ink]
    }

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
    /// The Queue's Select mode; its selection bar takes the tab bar's place.
    @State private var selectingQueue = false
    @State private var selectingFinished = false
    @State private var searchText = ""
    @State private var searchTokens: [FilterToken] = []
    /// A link another app sent; the Add sheet checks it and the owner decides.
    @State private var incoming: String?
    @AppStorage(SaveFolder.askedKey) private var askedSaveFolder = false

    var body: some View {
        Group {
            if let failure = model.failure {
                ContentUnavailableView("Ferry could not start", systemImage: "exclamationmark.triangle", description: Text(failure))
            } else {
                tabs
            }
        }
        .safeAreaInset(edge: .bottom) {
            if model.failure == nil {
                // Clear of the floating tab bar (58 points and 2 below it) by 12, so the toast
                // never touches it (design review, 2026-11-19).
                UndoBar(model: model).padding(.bottom, 72)
            }
        }
        .motion(Motion.state, value: model.pendingRemoval?.ids)
        .sheet(isPresented: $adding, onDismiss: { incoming = nil }) {
            AddSheet(model: model, incoming: incoming)
        }
        // Nothing is queued without the owner: the link lands in the Add sheet, which checks it
        // and offers Download, and Store.add stays the only gate (AGENTS.md).
        .onOpenURL { url in
            // A .torrent opened from Files or a browser's download: kept, and offered as its magnet.
            let opened = url.isFileURL && url.pathExtension.lowercased() == "torrent" ? model.admitTorrent(url) : nil
            guard let link = opened ?? Self.link(from: url) else { return }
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
                stack { QueueView(model: model, adding: $adding, settings: $settings, selecting: $selectingQueue, showFinished: { tab = .finished }) }
            }
            Tab(value: AppTab.finished) {
                stack { FinishedView(model: model, settings: $settings, selecting: $selectingFinished) }
            }
            Tab(value: AppTab.search) {
                stack { SearchView(model: model, text: $searchText, tokens: $searchTokens) }
            }
        }
    }

    /// Each tab's own root carries the bar, so a pushed screen covers it as before, and the
    /// system bar is hidden under it.
    private func stack(@ViewBuilder _ content: () -> some View) -> some View {
        ListDetail(model: model, list: content()
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // Downloads still to come; a failed one waits on the owner, not on Ferry.
                if !(tab == .queue && selectingQueue) && !(tab == .finished && selectingFinished) {
                    TabStrip(tab: $tab, queued: model.queue.filter { $0.state != .failed }.count)
                }
            }
            .toolbar(.hidden, for: .tabBar))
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
            // Rows fade softly under the floating bar; the hard edge drew a full-width band
            // that read as a bar of its own (owner, 2026-11-19).
            .scrollEdgeEffectStyle(.soft, for: .bottom)
    }
}

enum AppTab: Hashable {
    case queue, finished, search
}

/// Ferry's own tab bar, a floating glass capsule as Instagram's. The selection is one pill on a
/// track: a press glides it under the finger, a drag carries it across the places, and lifting
/// chooses the place it rests on. The iOS 26 bar swells into a lens under the finger, which no
/// API turns off, and the owner found it loud (2026-11-19); this glass does not react to touch.
struct TabStrip: View {
    @Binding var tab: AppTab
    let queued: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var textSize
    /// Under the keyboard, as every tab bar sits; in the safe-area inset it would ride above it.
    @State private var typing = false
    /// The pill's place on the track, in items: 0 is Queue, 2 is Search, fractions between.
    @State private var pill: Double = 0
    /// The item under the finger while it is down.
    @State private var pressed: Int?
    @State private var width: CGFloat = 0

    private static let items: [(tab: AppTab, title: String, symbol: String)] = [
        (.queue, "Queue", "arrow.down.circle"),
        (.finished, "Finished", "checkmark.circle"),
        (.search, "Search", "magnifyingglass"),
    ]
    private var index: Int { Self.items.firstIndex { $0.tab == tab } ?? 0 }
    private var settle: Animation? { reduceMotion ? nil : .snappy(duration: 0.26) }

    var body: some View {
        bar
            .opacity(typing ? 0 : 1)
            .frame(height: typing ? 0 : nil, alignment: .top)
            .clipped()
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in typing = true }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in typing = false }
    }

    private var bar: some View {
        HStack(spacing: 0) {
            ForEach(Self.items.indices, id: \.self) { item($0) }
        }
        .background(alignment: .leading) {
            // A tenth of ink reads the same on light and dark glass.
            Capsule()
                .fill(Palette.ink.opacity(pressed == nil ? 0.1 : 0.14))
                .frame(width: width / Double(Self.items.count))
                .offset(x: pill * width / Double(Self.items.count))
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .contentShape(Capsule())
        .gesture(track)
        .onAppear { pill = Double(index) }
        // A change from elsewhere, such as the Queue's link to Finished.
        .onChange(of: tab) { _, _ in
            guard pressed == nil else { return }
            withAnimation(settle) { pill = Double(index) }
        }
        .sensoryFeedback(.selection, trigger: pressed) { old, new in old != nil && new != nil }
        .padding(4)
        .glassEffect(.regular, in: Capsule())
        .frame(maxWidth: 360)
        .padding(.horizontal, 24)
        .padding(.bottom, 2)
    }

    private var track: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { drag in
                guard width > 0 else { return }
                let step = width / Double(Self.items.count)
                let place = min(max(drag.location.x / step - 0.5, 0), Double(Self.items.count - 1))
                if pressed == nil {
                    // The first touch glides the pill to the finger; after that it follows it.
                    withAnimation(settle) { pill = place }
                } else {
                    pill = place
                }
                pressed = Int(place.rounded())
            }
            .onEnded { _ in
                let chosen = pressed ?? index
                pressed = nil
                // The screen changes at once; only the pill moves, so nothing else animates.
                tab = Self.items[chosen].tab
                withAnimation(settle) { pill = Double(chosen) }
            }
    }

    private func item(_ i: Int) -> some View {
        let (value, title, symbol) = Self.items[i]
        let lit = (pressed ?? index) == i
        let badge = value == .queue ? queued : 0
        return VStack(spacing: 1) {
            // The magnifier has no filled form; weight alone marks it.
            Image(systemName: lit && symbol != "magnifyingglass" ? symbol + ".fill" : symbol)
                .font(.system(size: 19, weight: lit ? .semibold : .regular))
                .frame(width: 28, height: 26)
                .overlay(alignment: .topTrailing) {
                    if badge > 0 {
                        Text("\(badge)")
                            .font(.system(size: 11, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(Palette.ground)
                            .padding(.horizontal, 4)
                            .frame(minWidth: 17, minHeight: 17)
                            .background(Palette.ink, in: Capsule())
                            // A cut ring, so the badge stays apart from the filled glyph.
                            .padding(1.5)
                            .background(Palette.raised, in: Capsule())
                            .offset(x: 10, y: -4)
                    }
                }
            // At the largest sizes the words were cut to "Que… Finis…"; the glyphs stay and a
            // long press shows the name large, as the system bar does.
            if !textSize.isAccessibilitySize {
                Text(title)
                    .font(.legible(.caption2, weight: lit ? .semibold : .medium))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(lit ? Palette.ink : Palette.slate)
        .frame(maxWidth: .infinity, minHeight: 50)
        // The bar is a navigation strip: big text would push it over the rows it serves.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityElement(children: .ignore)
        .accessibilityShowsLargeContentViewer {
            Label(title, systemImage: symbol)
        }
        .accessibilityLabel(title)
        .accessibilityValue(badge > 0 ? "\(badge) in the queue" : "")
        .accessibilityAddTraits(tab == value ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction {
            tab = value
            pill = Double(i)
        }
    }
}
