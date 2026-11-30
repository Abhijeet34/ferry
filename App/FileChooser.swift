import FerryTorrent
import SwiftUI

/// Which of a torrent's files to fetch: folders that fold, a folder chosen in part, Select all and a
/// filter (PLAN.md Phase 4). At least one file stays chosen, since a torrent with none has nothing to
/// place. Large from the start when there are more than 20 files, so the list is not a peephole.
struct FileChooser: View {
    let files: [TorrentFile]
    let onDone: ([Bool]) -> Void
    @State private var wanted: [Bool]
    @State private var filter = ""
    @Environment(\.dismiss) private var dismiss

    init(files: [TorrentFile], onDone: @escaping ([Bool]) -> Void) {
        self.files = files
        self.onDone = onDone
        _wanted = State(initialValue: files.map(\.wanted))
        // Once: the files never change while the sheet is open, and every tap redraws it.
        tree = Self.tree(of: files)
    }

    private let tree: Node

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if filter.isEmpty {
                        ForEach(tree.children) { node($0) }
                    } else {
                        // Filtered, the folders would hide what matched; the matches are listed flat.
                        ForEach(matches, id: \.self) { fileRow($0, showsFolder: true) }
                    }
                } header: {
                    HStack {
                        Text(summary).sectionHeading()
                        Spacer()
                        Button(wanted.allSatisfy { $0 } ? "Choose none" : "Choose all") {
                            let all = !wanted.allSatisfy { $0 }
                            wanted = wanted.map { _ in all }
                        }
                        .font(.legible(.subheadline, weight: .semibold))
                    }
                } footer: {
                    if !wanted.contains(true) {
                        Text("Choose at least one file.").foregroundStyle(Palette.fault)
                    }
                }
            }
            .searchable(text: $filter, placement: .navigationBarDrawer(displayMode: .always), prompt: "Filter files")
            .navigationTitle("Files")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        onDone(wanted)
                        dismiss()
                    }
                    .disabled(!wanted.contains(true))
                }
            }
        }
        .presentationDetents(files.count > 20 ? [.large] : [.medium, .large])
    }

    private var summary: String {
        let chosen = wanted.indices.filter { wanted[$0] }
        let bytes = chosen.reduce(Int64(0)) { $0 + files[$1].size }
        return "\(chosen.count) of \(files.count) · \(Format.bytes(bytes))"
    }

    private var matches: [Int] {
        files.indices.filter { files[$0].path.localizedCaseInsensitiveContains(filter) }
    }

    // MARK: Tree

    private final class Node: Identifiable {
        let id: String
        let name: String
        var children: [Node] = []
        /// The file's index for a leaf; nil for a folder.
        var file: Int?
        var indices: [Int] = []

        init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    /// Folders from the paths; the torrent's own top folder, shared by every file, is left out.
    private static func tree(of files: [TorrentFile]) -> Node {
        let root = Node(id: "", name: "")
        let parts = files.map { $0.path.split(separator: "/").map(String.init) }
        let shared = files.count > 1 && Set(parts.compactMap(\.first)).count == 1 && parts.allSatisfy { $0.count > 1 }
        for (index, full) in parts.enumerated() {
            var node = root
            let path = shared ? Array(full.dropFirst()) : full
            for (depth, name) in path.enumerated() {
                node.indices.append(index)
                let id = path.prefix(depth + 1).joined(separator: "/")
                if let next = node.children.first(where: { $0.id == id }) {
                    node = next
                } else {
                    let next = Node(id: id, name: name)
                    node.children.append(next)
                    node = next
                }
            }
            node.file = index
            node.indices.append(index)
        }
        return root
    }

    private func node(_ node: Node) -> AnyView {
        if let file = node.file {
            return AnyView(fileRow(file, showsFolder: false))
        }
        return AnyView(
            DisclosureGroup {
                ForEach(node.children) { self.node($0) }
            } label: {
                folderRow(node)
            }
        )
    }

    private enum Mark { case all, some, none }

    private func mark(_ indices: [Int]) -> Mark {
        let chosen = indices.filter { wanted[$0] }.count
        return chosen == indices.count ? .all : chosen == 0 ? .none : .some
    }

    private func folderRow(_ node: Node) -> some View {
        let state = mark(node.indices)
        let bytes = node.indices.reduce(Int64(0)) { $0 + files[$1].size }
        return Button {
            let choose = state != .all
            for index in node.indices { wanted[index] = choose }
        } label: {
            row(icon: "folder", name: node.name, detail: "\(node.indices.count) files · \(Format.bytes(bytes))", mark: state)
        }
        .buttonStyle(.plain)
        .accessibilityValue(state == .all ? "chosen" : state == .none ? "not chosen" : "some chosen")
    }

    private func fileRow(_ index: Int, showsFolder: Bool) -> some View {
        let file = files[index]
        let name = showsFolder ? file.path : String(file.path.split(separator: "/").last ?? "")
        var detail = Format.bytes(file.size)
        if file.done > 0 { detail += file.done >= file.size ? " · arrived" : " · \(Format.bytes(file.done)) arrived" }
        return Button {
            wanted[index].toggle()
        } label: {
            row(icon: nil, name: name, detail: detail, mark: wanted[index] ? .all : .none)
        }
        .buttonStyle(.plain)
        .accessibilityValue(wanted[index] ? "chosen" : "not chosen")
    }

    private func row(icon: String?, name: String, detail: String, mark: Mark) -> some View {
        HStack(spacing: 12) {
            Image(systemName: mark == .all ? "checkmark.circle.fill" : mark == .some ? "minus.circle.fill" : "circle")
                .font(.system(size: 22))
                .foregroundStyle(mark == .none ? Palette.slate : Palette.ink)
                .accessibilityHidden(true)
            if let icon {
                Image(systemName: icon).foregroundStyle(Palette.slate).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.legible(.body)).foregroundStyle(Palette.ink).lineLimit(2)
                Text(detail).font(.legible(.footnote)).foregroundStyle(Palette.slate).monospacedDigit()
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
