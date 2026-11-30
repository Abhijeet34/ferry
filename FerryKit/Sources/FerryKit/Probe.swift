import Foundation

/// What a server says about a URL before any body bytes are fetched.
public struct ProbeResult: Sendable, Equatable {
    public var length: Int64?
    public var acceptsRanges: Bool
    /// The ETag if the server sent one, else Last-Modified; resume is only safe while it holds.
    public var validator: String?
    /// Already sanitized: from `Content-Disposition`, else the final URL after redirects.
    public var fileName: String = FileName.fallback
    /// The server answered with a page for people to read, not a file to save.
    public var isWebPage = false
    /// The server names it a .torrent file (`application/x-bittorrent`), whatever its link ends in.
    public var isTorrent = false
}

public enum DownloadError: Error, Equatable {
    case httpStatus(Int)
    case unexpectedContentRange(expectedStart: Int64, got: String?)
    case validatorChanged
    case unknownLength
    case shortRead(segmentStart: Int64)
    case io(errno: Int32)
    /// The finished file's SHA-256 differs from the one the owner supplied.
    case checksumMismatch(expected: String, actual: String)
    /// The file needs `needed` more bytes than the disk has free, found before fetching any of it.
    case notEnoughSpace(needed: Int64)
    /// Keep anyway was asked of a download that is not a failed checksum match.
    case checksumNotMismatched
    /// yt-dlp found no stream Ferry can fetch for a media link's page, or Ferry cannot ask it.
    case mediaUnavailable
}

public enum Validator {
    /// The validator to send in `If-Range`, or nil for a weak ETag, which RFC 9110 section
    /// 13.1.5 forbids there: a strict server then ignores Range and sends the whole file.
    public static func ifRange(_ validator: String?) -> String? {
        guard let validator, !validator.hasPrefix("W/") else { return nil }
        return validator
    }

    /// Whether a 206 still comes from the file that was probed. With If-Range the server checks
    /// that itself; with a weak ETag, which cannot go in If-Range, the response's own ETag must match.
    public static func holds(_ validator: String?, for response: HTTPURLResponse?) -> Bool {
        guard let validator, validator.hasPrefix("W/") else { return true }
        return response?.value(forHTTPHeaderField: "ETag") == validator
    }
}

public enum Probe {
    /// Probes with a one-byte ranged GET rather than HEAD, because many servers answer HEAD
    /// with different headers (or not at all) than the GET that follows.
    public static func run(_ url: URL, session: URLSession) async throws -> ProbeResult {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let (bytes, response) = try await session.bytes(for: request)
        // The body is not needed; a server that ignored Range would otherwise stream the whole file.
        bytes.task.cancel()
        guard let http = response as? HTTPURLResponse else { throw DownloadError.httpStatus(-1) }
        let validator = http.value(forHTTPHeaderField: "ETag") ?? http.value(forHTTPHeaderField: "Last-Modified")
        let fileName = FileName.resolve(
            contentDisposition: http.value(forHTTPHeaderField: "Content-Disposition"),
            url: http.url ?? url
        )
        // A page says so in its type; `attachment` means the server wants even a page saved.
        let mime = http.mimeType?.lowercased() ?? ""
        let attachment = http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment") ?? false
        let isWebPage = (mime == "text/html" || mime == "application/xhtml+xml") && !attachment
        let isTorrent = mime == "application/x-bittorrent"
        switch http.statusCode {
        case 206:
            let total = http.value(forHTTPHeaderField: "Content-Range").flatMap(parseTotal)
            return ProbeResult(length: total, acceptsRanges: total != nil, validator: validator, fileName: fileName,
                               isWebPage: isWebPage, isTorrent: isTorrent)
        case 200:
            let length = http.expectedContentLength >= 0 ? http.expectedContentLength : nil
            return ProbeResult(length: length, acceptsRanges: false, validator: validator, fileName: fileName,
                               isWebPage: isWebPage, isTorrent: isTorrent)
        default:
            throw DownloadError.httpStatus(http.statusCode)
        }
    }

    /// `bytes 0-0/12345` -> 12345; `bytes 0-0/*` -> nil.
    static func parseTotal(_ contentRange: String) -> Int64? {
        guard let slash = contentRange.lastIndex(of: "/") else { return nil }
        return Int64(contentRange[contentRange.index(after: slash)...].trimmingCharacters(in: .whitespaces))
    }
}
