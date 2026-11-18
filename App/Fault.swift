import FerryKit
import UIKit

/// Ferry's own sentence for an engine error; the server's raw words stay in the details.
extension DownloadRecord {
    /// Failed on a checksum mismatch: the way out is Download again, not Retry. The same rule as
    /// `Fault`'s headline, without its regex, for row bodies that redraw every second.
    var checksumMismatch: Bool {
        guard let error = lastError else { return false }
        return error.contains("checksumMismatch") && !error.contains("httpStatus(")
    }
}

struct Fault {
    let headline: String
    let short: String
    let detail: String
    let pasteNewLink: Bool
    /// A checksum mismatch: retrying would only re-check the same bytes, so the way out is
    /// Download again, or Keep anyway behind a confirmation.
    var checksum: Bool { headline == Self.checksumHeadline }
    static let checksumHeadline = "This file does not match its checksum"

    init(_ raw: String?) {
        let raw = raw ?? ""
        let status = raw.firstMatch(of: /httpStatus\((\d+)\)/).flatMap { Int($0.1) }
        switch status {
        case 404?, 410?:
            self.init("This file is no longer on the server", "No longer on the server",
                      "Nothing was saved. Retry uses the same link; if the file moved, use its new one.", true)
        case 401?, 403?:
            self.init("The server refused the download", "Server refused · \(status ?? 0)",
                      "The link may have expired or need a sign-in. Get a fresh link where you found this one.", true)
        case let code? where code >= 500:
            self.init("The server had a problem", "Server error · \(code)", "This is on the server's side. Retry in a while.", false)
        case let code?:
            self.init("The server refused the download", "Server refused · \(code)", "Retry, or get a fresh link where you found this one.", true)
        case nil where raw.contains("checksumMismatch"):
            self.init(Self.checksumHeadline, "Does not match its checksum",
                      "It may be damaged or changed on the way. Ferry keeps it out of the Ferry folder so nothing opens it by mistake.", false)
        case nil where raw.contains("notEnoughSpace"):
            let needed = raw.firstMatch(of: /notEnoughSpace\(needed: (\d+)\)/).flatMap { Int64($0.1) }
            let amount = needed.map(Format.bytes) ?? "some space"
            self.init("Not enough space", "Needs \(amount) more space",
                      "Free up \(amount) on this \(UIDevice.current.localizedModel), then retry. Nothing was downloaded.", false)
        case nil where raw.contains("io(errno: 28)"):
            self.init("Not enough space", "Not enough space", "Free up space, then retry; what arrived so far is kept.", false)
        case nil where raw.contains("validatorChanged"):
            self.init("The file changed on the server", "Changed on the server", "Retry starts it again from the beginning.", false)
        default:
            self.init("The download stopped", "Stopped", "Retry picks up where it left off.", false)
        }
    }

    /// What the server said, in words, for the detail's "From the server" row.
    /// Nil when the fault is not the server's answer, such as a checksum mismatch.
    static func reply(_ raw: String?) -> String? {
        guard let status = raw?.firstMatch(of: /httpStatus\((\d+)\)/).flatMap({ Int($0.1) }) else { return nil }
        return "\(status) · \(HTTPURLResponse.localizedString(forStatusCode: status))"
    }

    /// The two hashes of a checksum mismatch, from the engine's error text.
    static func hashes(_ raw: String?) -> (expected: String, actual: String)? {
        guard let match = raw?.firstMatch(of: /checksumMismatch\(expected: "([0-9a-fA-F]+)", actual: "([0-9a-fA-F]+)"\)/) else { return nil }
        return (String(match.1), String(match.2))
    }

    /// "8f3c…a91e": the ends of a hash, which is how people compare them.
    static func short(_ hash: String) -> String {
        hash.count > 10 ? "\(hash.prefix(4))…\(hash.suffix(4))" : hash
    }

    private init(_ headline: String, _ short: String, _ detail: String, _ paste: Bool) {
        self.headline = headline
        self.short = short
        self.detail = detail
        pasteNewLink = paste
    }
}
