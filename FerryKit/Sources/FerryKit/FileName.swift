import Foundation

/// Turns what a server says a file is called into a name that is safe to create in the
/// downloads folder. Every server-supplied name passes through `sanitize`, because the header
/// is attacker-controlled: `../`, absolute paths and control characters must never reach a path.
public enum FileName {
    /// The longest name APFS accepts, in UTF-8 bytes.
    static let maxBytes = 255
    static let fallback = "download"

    /// The name for a download: `filename*` (RFC 6266 with RFC 8187 encoding) wins over
    /// `filename`, which may carry RFC 2047 encoded words; with neither, the URL's last path
    /// component; with none of those, "download".
    public static func resolve(contentDisposition: String?, url: URL) -> String {
        if let header = contentDisposition {
            let params = parameters(header)
            if let extended = params["filename*"].flatMap(decodeExtended) {
                return sanitize(extended)
            }
            if let plain = params["filename"] {
                return sanitize(decodeEncodedWords(plain))
            }
        }
        let last = url.lastPathComponent
        return sanitize(last == "/" ? "" : last)
    }

    /// Keeps only the final path component, drops control and reserved characters and leading
    /// dots, and caps the UTF-8 length at 255 bytes while keeping a short extension.
    /// A page's title as a file name: its slashes and colons are words here, not a path, so
    /// "AC/DC: Live" is "AC-DC - Live" rather than the "DC- Live" a path would leave.
    public static func fromTitle(_ title: String) -> String {
        let spelled = title.replacingOccurrences(of: ": ", with: " - ")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
        return sanitize(spelled)
    }

    public static func sanitize(_ raw: String) -> String {
        let lastComponent = raw.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init) ?? ""
        var scalars = String.UnicodeScalarView()
        for scalar in lastComponent.unicodeScalars {
            if scalar.properties.generalCategory == .control || scalar == ":" { continue }
            // Bidirectional overrides can make "exe.txt" display as "txt.exe".
            if (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value) { continue }
            scalars.append(scalar)
        }
        var name = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        // A leading dot hides the file in Files.app, and "." or ".." name a directory.
        while name.hasPrefix(".") { name.removeFirst() }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return fallback }
        return truncated(name)
    }

    /// Moves a finished file or folder to `preferred` in `folder`, or `preferred 2.ext`,
    /// `preferred 3.ext` and so on when the name is taken, so a new download never overwrites an
    /// older one. Returns the name used. Shared by the web and torrent engines.
    public static func move(_ source: URL, preferred: String, into folder: URL) throws -> String {
        let stem = (preferred as NSString).deletingPathExtension
        let ext = (preferred as NSString).pathExtension
        var attempt = 1
        while true {
            // Shortened to fit: a 255-byte name plus " 2" was refused as too long, not as taken.
            let name = attempt == 1 ? preferred : fitted(stem: stem, number: attempt, ext: ext)
            do {
                try FileManager.default.moveItem(at: source, to: folder.appending(path: name))
                return name
            } catch CocoaError.fileWriteFileExists {
                attempt += 1
            }
        }
    }

    /// "stem 2.ext", with the stem shortened so the whole name stays within the limit.
    static func fitted(stem: String, number: Int, ext: String) -> String {
        let suffix = " \(number)" + (ext.isEmpty ? "" : ".\(ext)")
        var stem = stem
        while !stem.isEmpty, stem.utf8.count + suffix.utf8.count > maxBytes { stem.removeLast() }
        return stem + suffix
    }

    private static func truncated(_ name: String) -> String {
        guard name.utf8.count > maxBytes else { return name }
        let ext = (name as NSString).pathExtension
        let keepExt = !ext.isEmpty && ext.utf8.count <= 16
        let suffix = keepExt ? "." + ext : ""
        var stem = keepExt ? String(name.dropLast(suffix.count)) : name
        while stem.utf8.count + suffix.utf8.count > maxBytes { stem.removeLast() }
        return stem + suffix
    }

    // MARK: - Content-Disposition parsing

    /// `attachment; filename="a b.zip"; filename*=UTF-8''a%20b.zip` -> lowercased keys to raw values.
    static func parameters(_ header: String) -> [String: String] {
        var result: [String: String] = [:]
        var index = header.startIndex
        // The disposition type comes first and is not a parameter.
        guard let firstSemicolon = header.firstIndex(of: ";") else { return result }
        index = header.index(after: firstSemicolon)
        while index < header.endIndex {
            while index < header.endIndex, header[index] == " " || header[index] == "\t" || header[index] == ";" {
                index = header.index(after: index)
            }
            guard let equals = header[index...].firstIndex(of: "=") else { break }
            let key = header[index..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            index = header.index(after: equals)
            while index < header.endIndex, header[index] == " " { index = header.index(after: index) }
            var value = ""
            if index < header.endIndex, header[index] == "\"" {
                index = header.index(after: index)
                while index < header.endIndex, header[index] != "\"" {
                    if header[index] == "\\" {
                        let next = header.index(after: index)
                        if next < header.endIndex { index = next }
                    }
                    value.append(header[index])
                    index = header.index(after: index)
                }
                if index < header.endIndex { index = header.index(after: index) }
            } else {
                let end = header[index...].firstIndex(of: ";") ?? header.endIndex
                value = header[index..<end].trimmingCharacters(in: .whitespaces)
                index = end
            }
            if !key.isEmpty, result[key] == nil { result[key] = value }
        }
        return result
    }

    /// RFC 8187 `charset'language'percent-encoded`; UTF-8 and ISO-8859-1 are the two charsets
    /// the RFC requires, and anything else is ignored so the plain `filename` is used instead.
    static func decodeExtended(_ value: String) -> String? {
        let parts = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let encoding: String.Encoding
        switch parts[0].lowercased() {
        case "utf-8": encoding = .utf8
        case "iso-8859-1": encoding = .isoLatin1
        default: return nil
        }
        guard let bytes = percentDecodedBytes(String(parts[2])) else { return nil }
        return String(data: Data(bytes), encoding: encoding)
    }

    private static func percentDecodedBytes(_ text: String) -> [UInt8]? {
        var bytes: [UInt8] = []
        var iterator = Array(text.utf8).makeIterator()
        while let byte = iterator.next() {
            if byte == UInt8(ascii: "%") {
                guard let high = iterator.next(), let low = iterator.next(),
                      let value = UInt8(String(decoding: [high, low], as: UTF8.self), radix: 16) else { return nil }
                bytes.append(value)
            } else {
                bytes.append(byte)
            }
        }
        return bytes
    }

    /// Decodes RFC 2047 `=?charset?B|Q?text?=` words, which servers put in `filename` although
    /// RFC 6266 does not allow it; text outside encoded words is kept as is.
    static func decodeEncodedWords(_ value: String) -> String {
        let pattern = /=\?([^?]+)\?([bBqQ])\?([^?]*)\?=/
        var output = ""
        var rest = Substring(value)
        var previousWasWord = false
        while let match = rest.firstMatch(of: pattern) {
            let between = rest[rest.startIndex..<match.range.lowerBound]
            // Whitespace between two adjacent encoded words is not part of the text (RFC 2047, 6.2).
            if !(previousWasWord && between.allSatisfy(\.isWhitespace)) { output += between }
            let charset = match.1.lowercased()
            let encoding: String.Encoding = charset == "utf-8" ? .utf8 : charset == "iso-8859-1" ? .isoLatin1 : .utf8
            var decoded: String?
            if match.2.lowercased() == "b" {
                decoded = Data(base64Encoded: String(match.3)).flatMap { String(data: $0, encoding: encoding) }
            } else {
                let text = match.3.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "=", with: "%")
                decoded = percentDecodedBytes(text).flatMap { String(data: Data($0), encoding: encoding) }
            }
            output += decoded ?? String(rest[match.range])
            rest = rest[match.range.upperBound...]
            previousWasWord = true
        }
        return output + rest
    }
}
