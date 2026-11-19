import FerryKit
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

/// Where finished downloads go: Ferry's own folder, or one the owner picked in Files, kept as a
/// bookmark so the choice outlives relaunches. Partial files stay in Ferry either way; only a
/// finished file moves (approved plan, 2026-11-19).
enum SaveFolder {
    static let bookmarkKey = "saveFolderBookmark"
    /// Set once the owner has answered the first-run question; tests pass `-saveFolderAsked YES`.
    static let askedKey = "saveFolderAsked"
    /// Folders resolved this run. Access stays open for the app's life, so Open, Share and Remove
    /// reach files there without each pairing its own start and stop.
    private static let opened = Mutex<[Data: URL]>([:])

    static var bookmark: Data? { UserDefaults.standard.data(forKey: bookmarkKey) }

    static func choose(_ url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(data, forKey: bookmarkKey)
        UserDefaults.standard.set(true, forKey: askedKey)
    }

    static func useFerry() {
        UserDefaults.standard.removeObject(forKey: bookmarkKey)
        UserDefaults.standard.set(true, forKey: askedKey)
    }

    /// Asked by the engine each time a file finishes, on its own executor.
    static func target() -> DownloadEngine.SaveTarget {
        guard let data = bookmark else { return .ferry }
        guard let url = open(data) else { return .unavailable }
        return .folder(url, bookmark: data)
    }

    /// The folder behind a bookmark, or nil when it cannot be found, such as an unplugged drive.
    static func open(_ data: Data) -> URL? {
        if let url = opened.withLock({ $0[data] }) { return url }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        _ = url.startAccessingSecurityScopedResource()
        opened.withLock { $0[data] = url }
        // A stale bookmark still resolves; renewing the saved one keeps it resolving.
        if stale, data == bookmark, let renewed = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(renewed, forKey: bookmarkKey)
            opened.withLock { $0[renewed] = url }
        }
        return url
    }

    /// The folder's name as Files shows it, or "Ferry" for Ferry's own.
    static func name(of data: Data?) -> String {
        guard let data else { return "Ferry" }
        return open(data)?.lastPathComponent ?? "Folder not found"
    }
}

/// The first-run question: asked once, before the first download, and never again.
struct SaveFolderQuestion: View {
    let done: () -> Void
    @State private var picking = false
    @State private var failure: String?
    @State private var height: CGFloat = 320

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 8) {
                Text("Where should downloads go?")
                    .font(.legible(.headline))
                    .foregroundStyle(Palette.ink)
                    .accessibilityAddTraits(.isHeader)
                Text("Ferry's folder is in Files, under On My \(UIDevice.current.localizedModel). Change this any time in Settings.")
                    .font(.legible(.subheadline))
                    .foregroundStyle(Palette.slate)
                if let failure {
                    Text(failure)
                        .font(.legible(.footnote))
                        .foregroundStyle(Palette.fault)
                }
            }
            .multilineTextAlignment(.center)
            VStack(spacing: 10) {
                Button {
                    SaveFolder.useFerry()
                    done()
                } label: {
                    Text("Use Ferry's folder").frame(maxWidth: .infinity)
                }
                .buttonStyle(.primary)
                Button { picking = true } label: {
                    Text("Choose a folder…").frame(maxWidth: .infinity)
                }
                .buttonStyle(.tonal)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 20)
        .padding(.top, 28)
        .padding(.bottom, 12)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height = $0 }
        .presentationDetents([.height(height)])
        .presentationBackground(Palette.raised)
        // One tap answers it; swiping away would leave the question for the next launch.
        .interactiveDismissDisabled()
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            do {
                try SaveFolder.choose(result.get())
                done()
            } catch {
                failure = "Ferry could not use that folder. Choose another, or use Ferry's."
            }
        }
    }
}

/// Settings' Save to row: the folder's name, with Ferry's folder and Choose a folder in a menu.
struct SaveFolderRow: View {
    @State private var current = SaveFolder.name(of: SaveFolder.bookmark)
    @State private var picking = false
    @State private var failure: String?

    var body: some View {
        LabeledContent("Save to") {
            Menu {
                Button("Ferry's folder", systemImage: "folder") {
                    SaveFolder.useFerry()
                    current = SaveFolder.name(of: nil)
                }
                Button("Choose a folder…", systemImage: "folder.badge.plus") { picking = true }
            } label: {
                // Body size, as the system menu pickers beside it set their values.
                Label(current, systemImage: "chevron.up.chevron.down")
                    .labelStyle(TrailingIcon())
                    .font(.legible(.body))
            }
        }
        .font(.legible(.subheadline))
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            do {
                try SaveFolder.choose(result.get())
                current = SaveFolder.name(of: SaveFolder.bookmark)
                failure = nil
            } catch {
                failure = "Ferry could not use that folder. Choose another."
            }
        }
        if let failure {
            Text(failure)
                .font(.legible(.footnote))
                .foregroundStyle(Palette.fault)
        }
    }
}
