import FerryKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Share → Ferry from a browser or any app (Harbour frame 53): the shared link is checked in
/// place, and Download puts it in Ferry's queue through `Store.add`, the same gate as paste.
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let items = extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem } ?? []
        let sheet = ShareSheet(
            providers: items.flatMap { $0.attachments ?? [] },
            close: { [weak self] in self?.extensionContext?.completeRequest(returningItems: nil) }
        )
        let host = UIHostingController(rootView: sheet)
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}

private struct ShareSheet: View {
    let providers: [NSItemProvider]
    let close: () -> Void

    private enum Step: Equatable {
        /// `page` is a web page, queued as a media link whose video is found when it starts
        /// (PLAN.md Phase 4b): the extension has no room for Ferry's Python to look sooner.
        case reading, checking(URL), ready(URL, ProbeResult), magnet(URL), torrentFile, page(URL), noLink, refused(String), added
    }

    @State private var step = Step.reading

    // iOS shows a share extension at full height and ignores detents (iOS 27.2, measured
    // 2026-11-19), so frame 53's compact card becomes this sheet's top, Download within reach
    // of the facts it acts on.
    var body: some View {
        card
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Palette.raised)
            .tint(Palette.ink)
        .task { await read() }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 16) {
            ZStack {
                Text("Ferry")
                    .font(.legible(.headline))
                    .foregroundStyle(Palette.ink)
                    .accessibilityAddTraits(.isHeader)
                // Once added, Done is the one way out; a Cancel beside it would undo nothing.
                if step != .added {
                    HStack {
                        Button(action: close) {
                            RoundKey(systemImage: "xmark")
                        }
                        .roundKeyStyle()
                        .accessibilityLabel("Cancel")
                        Spacer()
                    }
                }
            }
            content
                .font(.legible(.subheadline))
                .padding(.bottom, 12)
            key
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .motion(Motion.state, value: step)
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .reading, .checking:
            Label("Asking the server about this link…", systemImage: "ellipsis").foregroundStyle(Palette.slate)
        case let .ready(_, result):
            VStack(alignment: .leading, spacing: 0) {
                Label(result.acceptsRanges ? "Link works · resumes if the connection drops" : "Link works · starts over if the connection drops", systemImage: "checkmark")
                    .foregroundStyle(Palette.ok)
                    .padding(.bottom, 8)
                fact("File", result.fileName)
                if let length = result.length { fact("Size", Format.bytes(length)) }
            }
        case .magnet:
            Label("Magnet link · the files come from other people sharing it", systemImage: "checkmark").foregroundStyle(Palette.ok)
        case .torrentFile:
            VStack(alignment: .leading, spacing: 4) {
                Label("This link is a .torrent file.", systemImage: "info.circle").foregroundStyle(Palette.ink)
                Text("Copy it and paste it in Ferry, which opens it to show the files it holds.").foregroundStyle(Palette.slate)
            }
        case .page:
            VStack(alignment: .leading, spacing: 4) {
                Label("A web page · Ferry looks for its video when the download starts", systemImage: "play.rectangle")
                    .foregroundStyle(Palette.ink)
                Text("If the page has none, it waits under Needs attention to be removed.").foregroundStyle(Palette.slate)
            }
        case .noLink:
            Label("Ferry found no link in what you shared.", systemImage: "exclamationmark.triangle").foregroundStyle(Palette.fault)
        case let .refused(why):
            Label(why, systemImage: "exclamationmark.triangle").foregroundStyle(Palette.fault)
        case .added:
            VStack(alignment: .leading, spacing: 4) {
                Label("In Ferry's queue", systemImage: "checkmark.circle.fill").foregroundStyle(Palette.ok)
                // The queue runs in Ferry; a share extension cannot start it.
                Text("It starts downloading when you next open Ferry.").foregroundStyle(Palette.slate)
            }
        }
    }

    private func fact(_ name: String, _ value: String) -> some View {
        LabeledContent(name) {
            Text(value).lineLimit(1).truncationMode(.middle)
        }
        .foregroundStyle(Palette.ink)
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.rule).frame(height: 1) }
    }

    @ViewBuilder private var key: some View {
        switch step {
        case let .magnet(url):
            Button { add(url) } label: { Text("Add to queue").frame(maxWidth: .infinity) }
                .buttonStyle(.primary)
        case let .page(url):
            Button { add(url, media: true) } label: { Text("Add as a video").frame(maxWidth: .infinity) }
                .buttonStyle(.primary)
        case let .ready(url, result):
            Button { add(url) } label: {
                HStack(spacing: 8) {
                    // It only queues the link; Ferry downloads it when next opened.
                    Text("Add to queue")
                    if let length = result.length { Text(Format.bytes(length)).opacity(0.7) }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.primary)
        case .added:
            Button(action: close) { Text("Done").frame(maxWidth: .infinity) }
                .buttonStyle(.tonal)
        default:
            EmptyView()
        }
    }

    private func read() async {
        guard let url = await Self.link(in: providers) else { step = .noLink; return }
        if url.scheme?.lowercased() == "magnet" {
            step = .magnet(url)
            return
        }
        if url.pathExtension.lowercased() == "torrent" {
            step = .torrentFile
            return
        }
        step = .checking(url)
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        do {
            let result = try await Probe.run(url, session: session)
            step = result.isTorrent ? .torrentFile : result.isWebPage ? .page(url) : .ready(url, result)
        } catch {
            step = .refused(Fault.linkCheck(error))
        }
    }

    private func add(_ url: URL, media: Bool = false) {
        do {
            try Store.appGroup("group.com.halderworks.ferry").add(url: url.absoluteString, media: media)
            step = .added
        } catch {
            step = .refused("Ferry could not add this link. \(error.localizedDescription)")
        }
    }

    /// The first web or magnet link shared: a URL item, else the first one inside shared text.
    private static func link(in providers: [NSItemProvider]) async -> URL? {
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL, accepts(url) {
                return url
            }
        }
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            guard let text = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String else { continue }
            let words = text.split(whereSeparator: { $0.isWhitespace || $0 == "," })
            if let url = words.lazy.compactMap({ URL(string: String($0)) }).first(where: accepts) { return url }
        }
        return nil
    }

    private static func accepts(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "magnet": true
        case "http", "https": url.host() != nil
        default: false
        }
    }
}
