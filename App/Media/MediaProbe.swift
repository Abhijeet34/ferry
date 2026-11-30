import FerryKit
import Foundation

/// A page's video as yt-dlp read it (PLAN.md Phase 4b): what Add shows before a format is picked.
struct MediaInfo: Equatable, Decodable, Sendable {
    /// One format Ferry offers: a yt-dlp format selector, `video+audio` when they come apart.
    struct Choice: Equatable, Hashable, Decodable, Sendable, Identifiable {
        let id: String
        let label: String
        let height: Int?
        let bytes: Int64?
        let audioOnly: Bool
    }

    let title: String?
    let duration: Double?
    let uploader: String?
    let site: String?
    let choices: [Choice]
}

/// Described as "media(...)", which Fault reads from a failed download's stored error.
enum MediaProbeError: Error, Equatable, CustomStringConvertible {
    /// yt-dlp knows no extractor for the page, or found no video on it.
    case unsupported
    case live
    case playlist
    /// Video is there, but in no format Ferry can play without ffmpeg.
    case noFormat
    case failed(String)

    var description: String {
        switch self {
        case .unsupported: "media(unsupported)"
        case .live: "media(live)"
        case .playlist: "media(playlist)"
        case .noFormat: "media(noformat)"
        case .failed(let reason): "media(failed: \(reason))"
        }
    }
}

/// Every Python call runs on this one thread: CPython is started on it once, and yt-dlp's
/// extractors and the challenge solver recurse deeper than a secondary thread's default 512 KiB
/// stack allows, so it gets 16 MiB, as the Phase 0b spike measured.
final class PythonThread: @unchecked Sendable {
    static let shared = PythonThread()

    private let condition = NSCondition()
    /// Guarded by `condition`.
    private var jobs: [() -> Void] = []
    private var thread: Thread?
    /// Why CPython could not start; read and written only on the thread.
    private var startFailure: String?

    /// Calls `module.function(argument)` and returns the text it returned.
    func call(_ module: String, _ function: String, _ argument: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            enqueue { [self] in
                if let startFailure {
                    continuation.resume(throwing: MediaProbeError.failed(startFailure))
                    return
                }
                var error = [CChar](repeating: 0, count: 2048)
                if let result = ferry_python_call(module, function, argument, &error, error.count) {
                    continuation.resume(returning: String(cString: result))
                    free(result)
                } else {
                    continuation.resume(throwing: MediaProbeError.failed(text(error)))
                }
            }
        }
    }

    private func enqueue(_ job: @escaping () -> Void) {
        condition.lock()
        jobs.append(job)
        if thread == nil {
            let thread = Thread { [self] in run() }
            thread.name = "ferry.python"
            thread.stackSize = 16 << 20
            self.thread = thread
            thread.start()
        }
        condition.signal()
        condition.unlock()
    }

    private func run() {
        let resources = Bundle.main.bundlePath
        let pycache = URL.cachesDirectory.appending(path: "pycache").path
        var error = [CChar](repeating: 0, count: 512)
        if ferry_python_start("\(resources)/python", "\(resources)/app", "\(resources)/app_packages", pycache, &error, error.count) != 0 {
            startFailure = text(error)
            EventLog.shared.append("python-start-failed \(startFailure ?? "")")
        }
        while true {
            condition.lock()
            while jobs.isEmpty { condition.wait() }
            let job = jobs.removeFirst()
            condition.unlock()
            job()
        }
    }
}

enum MediaProbe {
    /// yt-dlp's reading of `page`: title, length and the formats Ferry can download and play.
    static func probe(_ page: String) async throws -> MediaInfo {
        let reply = try await PythonThread.shared.call("ferry_media", "probe", page)
        struct Failure: Decodable { let error: String }
        let data = Data(reply.utf8)
        if let failure = try? JSONDecoder().decode(Failure.self, from: data) {
            switch failure.error {
            case "unsupported": throw MediaProbeError.unsupported
            case "live": throw MediaProbeError.live
            case "playlist": throw MediaProbeError.playlist
            case "noformat": throw MediaProbeError.noFormat
            default: throw MediaProbeError.failed(failure.error)
            }
        }
        return try JSONDecoder().decode(MediaInfo.self, from: data)
    }

    /// The page's title and fresh stream links in `format`, video before audio; asked before
    /// every run.
    static func streams(_ page: String, format: String?) async throws -> MediaFound {
        struct Request: Encodable { let url: String; let format: String? }
        struct Stream: Decodable { let url: String; let headers: [String: String]; let ext: String; let bytes: Int64? }
        struct Found: Decodable { let title: String?; let streams: [Stream] }
        struct Failure: Decodable { let error: String }
        let request = String(decoding: try JSONEncoder().encode(Request(url: page, format: format)), as: UTF8.self)
        let data = Data(try await PythonThread.shared.call("ferry_media", "streams", request).utf8)
        if let failure = try? JSONDecoder().decode(Failure.self, from: data) {
            throw failure.error == "noformat" ? MediaProbeError.noFormat
                : failure.error.contains("Unsupported URL") ? MediaProbeError.unsupported : MediaProbeError.failed(failure.error)
        }
        let found = try JSONDecoder().decode(Found.self, from: data)
        return MediaFound(title: found.title, streams: found.streams.compactMap { stream in
            URL(string: stream.url).map { MediaStream(url: $0, headers: stream.headers, ext: stream.ext, bytes: stream.bytes) }
        })
    }
}

/// A C string a call filled in, up to its terminating zero.
private func text(_ buffer: [CChar]) -> String {
    String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}
