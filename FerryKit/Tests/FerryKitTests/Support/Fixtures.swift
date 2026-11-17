import CryptoKit
import Foundation

enum Fixtures {
    /// A fresh directory under the sandbox's temporary directory; never the repository.
    static func tempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ferrykit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Writes `size` random bytes, so a misplaced or duplicated segment cannot hash equal by luck.
    static func randomFile(size: Int, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent("source.bin")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var generator = SystemRandomNumberGenerator()
        let chunk = 4 << 20
        var left = size
        while left > 0 {
            let count = min(chunk, left)
            var data = Data(count: count)
            data.withUnsafeMutableBytes { raw in
                let words = raw.bindMemory(to: UInt64.self)
                for index in words.indices { words[index] = generator.next() }
            }
            try handle.write(contentsOf: data)
            left -= count
        }
        return url
    }

    static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 4 << 20), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
