import FerryKit
import Foundation

// Downloads one stored download outside the test process, so a test can SIGKILL it mid-segment
// and prove a resume from what reached the shared store: `ferry-fetch <db> <id> <destination>`.
let arguments = CommandLine.arguments
guard arguments.count == 4, let id = Int64(arguments[2]) else {
    FileHandle.standardError.write(Data("usage: ferry-fetch <db> <download-id> <destination>\n".utf8))
    exit(64)
}
do {
    let store = try Store.shared(at: URL(fileURLWithPath: arguments[1]))
    guard let record = try store.downloads().first(where: { $0.id == id }), let url = URL(string: record.url) else {
        FileHandle.standardError.write(Data("ferry-fetch: no download \(id)\n".utf8))
        exit(65)
    }
    let download = SegmentedDownload(
        url: url,
        destination: URL(fileURLWithPath: arguments[3]),
        connections: 4,
        minSplit: 1 << 20,
        resume: try store.checkpoint(for: id),
        checkpointInterval: .milliseconds(50),
        checkpoint: { checkpoint in
            do {
                try store.saveCheckpoint(checkpoint, for: id)
            } catch {
                FileHandle.standardError.write(Data("ferry-fetch: checkpoint not saved: \(error)\n".utf8))
            }
        }
    )
    let stats = try await download.run()
    print("done bytes=\(stats.bytes) resumed=\(stats.resumedBytes)")
} catch {
    FileHandle.standardError.write(Data("ferry-fetch: \(error)\n".utf8))
    exit(1)
}
