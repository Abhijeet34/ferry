import Foundation
import Synchronization
import Testing
@testable import FerryKit

/// Reading a large file chunk by chunk must not hold the chunks: on 2026-11-18 the checksum
/// check of a 6 GB file grew Ferry's memory until the iPhone killed it.
@Suite("Memory while reading large files", .serialized)
struct MemoryTests {
    private static let gib: Int64 = 1 << 30
    /// Far below the file size; a loop that keeps its chunks crosses it within the first quarter.
    private static let budget: Int64 = 200 << 20

    private func footprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        precondition(status == KERN_SUCCESS)
        return Int64(info.phys_footprint)
    }

    /// A sparse file of `size` zero bytes: instant to make, and read back like any other.
    private func sparseFile(_ size: Int64, in dir: URL) throws -> URL {
        let url = dir.appending(path: "big.bin")
        #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(size))
        try handle.close()
        return url
    }

    @Test func hashingAGigabyteKeepsMemoryFlat() throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try sparseFile(Self.gib, in: dir)
        let before = footprint()
        let peak = Mutex<Int64>(0)
        _ = try SegmentedDownload.sha256(of: file, progress: { _ in
            let now = footprint()
            peak.withLock { $0 = max($0, now) }
        })
        #expect(peak.withLock { $0 } - before < Self.budget)
    }

    @Test func copyingAGigabyteChunkKeepsMemoryFlat() throws {
        let dir = try Fixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let chunk = try sparseFile(Self.gib, in: dir)
        let target = dir.appending(path: "target.bin")
        #expect(FileManager.default.createFile(atPath: target.path, contents: nil))
        let before = footprint()
        try RangeHandoff.write(chunk, into: target, at: 0, length: Self.gib)
        #expect(footprint() - before < Self.budget)
    }
}
