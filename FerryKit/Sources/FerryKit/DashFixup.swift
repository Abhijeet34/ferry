import Foundation

/// YouTube's DASH files are fragmented MP4 whose `moov` still declares the full duration while
/// holding no samples. AVFoundation counts that duration and then lays the fragments over it,
/// so a 634.6 s stream loads as 1269.1 s (decision 0005, measured on the iOS 27.2 simulator and macOS).
/// Zeroing the declared durations, as the spec allows for fragmented files, fixes the timing;
/// yt-dlp runs an ffmpeg fixup on DASH m4a for the same family of problems.
public enum DashFixup {
    public struct Patch: CustomStringConvertible, Sendable {
        public var box: String
        public var oldValue: UInt64
        public var description: String { "\(box)=\(oldValue)" }
    }

    /// Patches the file in place and returns what it changed; empty for a non-fragmented file.
    public static func zeroDeclaredDurations(of url: URL) throws -> [Patch] {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        guard var head = try handle.read(upToCount: 1 << 16) else { return [] }
        guard let moov = boxes(in: head, from: 0, to: head.count).first(where: { $0.type == "moov" }),
              boxes(in: head, from: moov.body, to: moov.end).contains(where: { $0.type == "mvex" })
        else { return [] }

        var patches: [Patch] = []
        func zero(_ box: Box, offsetV0: Int, offsetV1: Int) {
            let version = head[box.body]
            let at = box.body + (version == 1 ? offsetV1 : offsetV0)
            let width = version == 1 ? 8 : 4
            guard at + width <= box.end else { return }
            let old = head[at..<at + width].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            head.replaceSubrange(at..<at + width, with: Data(count: width))
            patches.append(Patch(box: box.type, oldValue: old))
        }
        // Offsets are from the start of each full box's version byte (ISO/IEC 14496-12).
        for box in boxes(in: head, from: moov.body, to: moov.end) {
            switch box.type {
            case "mvhd":
                zero(box, offsetV0: 16, offsetV1: 24)
            case "trak":
                for child in boxes(in: head, from: box.body, to: box.end) {
                    switch child.type {
                    case "tkhd":
                        zero(child, offsetV0: 20, offsetV1: 28)
                    case "mdia":
                        if let mdhd = boxes(in: head, from: child.body, to: child.end).first(where: { $0.type == "mdhd" }) {
                            zero(mdhd, offsetV0: 16, offsetV1: 24)
                        }
                    case "edts":
                        if let elst = boxes(in: head, from: child.body, to: child.end).first(where: { $0.type == "elst" }) {
                            // First entry's segment_duration; 0 means "the whole media" here.
                            zero(elst, offsetV0: 8, offsetV1: 8)
                        }
                    default:
                        break
                    }
                }
            default:
                break
            }
        }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: head)
        return patches
    }

    private struct Box {
        var type: String
        var body: Int // offset of the first byte after the header
        var end: Int
    }

    private static func boxes(in data: Data, from start: Int, to end: Int) -> [Box] {
        var result: [Box] = []
        var at = start
        while at + 8 <= end {
            var size = Int(data[at..<at + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            let type = String(decoding: data[at + 4..<at + 8], as: UTF8.self)
            var header = 8
            if size == 1, at + 16 <= end {
                size = Int(data[at + 8..<at + 16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
                header = 16
            } else if size == 0 {
                size = end - at
            }
            guard size >= header, at + size <= end else { break }
            result.append(Box(type: type, body: at + header, end: at + size))
            at += size
        }
        return result
    }
}
