import Foundation
import Synchronization

/// One CSV per run in Documents, written line by line so a process the system kills loses nothing.
/// Columns: seconds since start (wall clock, so time spent suspended counts), bytes so far,
/// app state, and a free-text note for events.
final class RunLog: Sendable {
    let url: URL
    let startDate: Date
    private let handle: Mutex<FileHandle>

    init(mode: String, startDate: Date = Date(), existing: URL? = nil) throws {
        self.startDate = startDate
        if let existing, FileManager.default.fileExists(atPath: existing.path) {
            url = existing
            let fileHandle = try FileHandle(forWritingTo: existing)
            try fileHandle.seekToEnd()
            handle = Mutex(fileHandle)
        } else {
            let stamp = ISO8601DateFormatter().string(from: startDate).replacingOccurrences(of: ":", with: "-")
            url = URL.documentsDirectory.appending(path: "run-\(mode)-\(stamp).csv")
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = Mutex(try FileHandle(forWritingTo: url))
            write("t_seconds,bytes,state,note")
        }
    }

    var elapsed: Double { Date().timeIntervalSince(startDate) }

    func row(bytes: Int64, state: String, note: String = "") {
        let safeNote = note.replacingOccurrences(of: ",", with: ";").replacingOccurrences(of: "\n", with: " ")
        write(String(format: "%.1f", elapsed) + ",\(bytes),\(state),\(safeNote)")
    }

    private func write(_ line: String) {
        handle.withLock { fileHandle in
            // Best-effort: a failed log line must not stop the measurement it is recording.
            try? fileHandle.write(contentsOf: Data((line + "\n").utf8))
        }
    }
}

/// Bytes received so far, written from engine queues and read by the sampler.
final class ByteCounter: Sendable {
    private let value = Atomic<Int64>(0)

    func store(_ bytes: Int64) { value.store(bytes, ordering: .relaxed) }
    func load() -> Int64 { value.load(ordering: .relaxed) }
}
