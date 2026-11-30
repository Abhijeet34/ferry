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
    /// "iPhone" or "iPad", read where UIDevice, which is main-actor only, cannot be: a fault is
    /// worded off the main actor too. A simulator reports the Mac's machine, so its model is read.
    static let deviceModel: String = {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            return simulated.hasPrefix("iPad") ? "iPad" : "iPhone"
        }
        var info = utsname()
        uname(&info)
        let machine: String = withUnsafeBytes(of: info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return machine.hasPrefix("iPad") ? "iPad" : "iPhone"
    }()

    let headline: String
    let short: String
    let detail: String
    let pasteNewLink: Bool
    /// A checksum mismatch: retrying would only re-check the same bytes, so the way out is
    /// Download again, or Keep anyway behind a confirmation.
    var checksum: Bool { headline == Self.checksumHeadline }
    static let checksumHeadline = "This file does not match its checksum"
    static let stoppedHeadline = "The download stopped"

    /// What the Add and Share sheets say when the link check fails: nothing has downloaded yet,
    /// so "The download stopped" would be untrue there.
    static func linkCheck(_ error: Error) -> String {
        let fault = Fault(String(describing: error))
        return fault.headline == stoppedHeadline ? "Ferry could not reach this link. Check your connection, or open it in your browser." : fault.headline
    }

    init(_ raw: String?) {
        let raw = raw ?? ""
        let status = raw.firstMatch(of: /httpStatus\((\d+)\)/).flatMap { Int($0.1) }
        switch status {
        case 404?, 410?:
            self.init("This file is no longer on the server", "No longer on the server",
                      "Retry tries the same link again. If the file has moved, copy its new link and tap Paste a new link.", true)
        case 401?, 403?:
            self.init("The server refused the download", "Server refused it",
                      "The link may have expired or need a sign-in. Get a fresh link where you found this one.", true)
        case let code? where code >= 500:
            self.init("The server had a problem", "Server error · \(code)", "This is on the server's side. Retry in a while.", false)
        case _?:
            self.init("The server refused the download", "Server refused it", "Retry, or get a fresh link where you found this one.", true)
        case nil where raw.contains("checksumMismatch"):
            self.init(Self.checksumHeadline, "Does not match its checksum",
                      "It may be damaged or changed on the way. Ferry keeps it out of your downloads folder so nothing opens it by mistake.", false)
        case nil where raw.contains("notEnoughSpace"):
            let needed = raw.firstMatch(of: /notEnoughSpace\(needed: (\d+)\)/).flatMap { Int64($0.1) }
            let amount = needed.map(Format.bytes) ?? "some space"
            self.init("Not enough space", "Needs \(amount) more space",
                      "Free up \(amount) on this \(Self.deviceModel), then retry. Nothing was downloaded.", false)
        case nil where raw.contains("io(errno: 28)"):
            self.init("Not enough space", "Not enough space", "Free up space, then retry; what arrived so far is kept.", false)
        case nil where raw.contains("mediaUnavailable") || raw.contains("media(unsupported)") || raw.contains("media(noformat)"):
            self.init("No video Ferry can save on this page", "No video found",
                      "Ferry looks for a video iPhone plays without converting it, and this page has none. Open it in your browser instead.", true)
        case nil where raw.contains("media(live)"):
            self.init("This is a live stream", "Live stream", "Ferry cannot save a stream while it is live. Retry once it has ended.", false)
        case nil where raw.contains("media(playlist)"):
            self.init("This link is a playlist", "Playlist", "Open one video from it, copy that link, and tap Paste a new link.", true)
        case nil where raw.contains("media(failed"):
            self.init("The site did not give Ferry the video", "Site refused it",
                      "Retry asks the site again; it may have changed what it sends, or need a sign-in Ferry does not have.", true)
        case nil where raw.contains("validatorChanged"):
            self.init("The file changed on the server", "Changed on the server", "Retry starts it again from the beginning.", false)
        default:
            self.init(Self.stoppedHeadline, "Stopped", "Retry tries again, from where it stopped if the server allows it.", false)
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
