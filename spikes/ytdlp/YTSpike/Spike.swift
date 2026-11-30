import AVFoundation
import FerryKit
import Foundation

/// One launch runs one probe and, with `-mux YES`, downloads and muxes its chosen formats.
/// Launch arguments: `-mode none|jsc`, `-url <page>`, `-mux YES`, `-fixup NO`, `-exit YES`.
/// Results land in Documents as `<mode>.json` (from Python), `host-<mode>.json` and `mux.json`.
@MainActor
enum Spike {
    static let defaultURL = "https://www.youtube.com/watch?v=aqz-KE-bpKQ"

    static func run(report: @escaping @MainActor (String) -> Void) async {
        let args = UserDefaults.standard
        let mode = args.string(forKey: "mode") ?? "jsc"
        let page = args.string(forKey: "url") ?? defaultURL
        let documents = URL.documentsDirectory
        let say: @MainActor (String) -> Void = { line in
            report(line)
            FileHandle.standardError.write(Data("spike: \(line)\n".utf8))
        }

        say("python probe, mode \(mode)")
        let probeOut = documents.appending(path: "\(mode).json")
        try? FileManager.default.removeItem(at: probeOut)
        let host = await runPython(mode: mode, page: page, out: probeOut.path)
        writeJSON(host, to: documents.appending(path: "host-\(mode).json"))
        say("python done: \(host)")

        if args.bool(forKey: "mux") {
            let result: [String: Any]
            do {
                result = try await downloadAndMux(probe: probeOut, in: documents, say: say)
            } catch {
                result = ["error": "\(error)"]
            }
            writeJSON(result, to: documents.appending(path: "mux.json"))
            say("mux done: \(result)")
        }
        if args.bool(forKey: "exit") {
            exit(0)
        }
    }

    // MARK: Python

    private static func runPython(mode: String, page: String, out: String) async -> [String: Any] {
        let resources = Bundle.main.resourcePath!
        let pycache = URL.cachesDirectory.appending(path: "pycache").path
        let pid = ProcessInfo.processInfo.processIdentifier
        let call = "import ferry_probe\nferry_probe.main(\(pythonList(["--mode", mode, "--out", out, "--host-pid", "\(pid)", page])))\n"
        return await withCheckedContinuation { continuation in
            // yt-dlp's extractors and the solver's parser recurse deeply; a secondary thread's
            // default 512 KiB stack is too small to trust, so give Python its own large one.
            let thread = Thread {
                let clock = ContinuousClock()
                var result: [String: Any] = ["host_pid": Int(pid)]
                var error = [CChar](repeating: 0, count: 512)
                let started = clock.now
                let ok = ferry_python_start(
                    "\(resources)/python", "\(resources)/app", "\(resources)/app_packages",
                    pycache, &error, error.count) == 0
                result["python_start_seconds"] = (clock.now - started).seconds
                if ok {
                    let ran = clock.now
                    result["python_run_ok"] = ferry_python_run(call) == 0
                    result["python_run_seconds"] = (clock.now - ran).seconds
                } else {
                    let bytes = error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                    result["python_start_error"] = String(decoding: bytes, as: UTF8.self)
                }
                continuation.resume(returning: result)
            }
            thread.stackSize = 16 << 20
            thread.start()
        }
    }

    /// A Python list literal of strings; JSON string syntax is valid Python for these values.
    private static func pythonList(_ items: [String]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: items, options: [.withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Download and mux

    struct SpikeError: Error, CustomStringConvertible {
        let description: String
    }

    private static func downloadAndMux(
        probe: URL, in documents: URL, say: @MainActor (String) -> Void
    ) async throws -> [String: Any] {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: probe)) as? [String: Any]
        guard let chosen = json?["chosen"] as? [[String: Any]], chosen.count == 2 else {
            throw SpikeError(description: "probe chose no video+audio pair")
        }
        var result: [String: Any] = ["expected_duration": json?["duration"] ?? NSNull()]
        var files: [URL] = []
        for format in chosen {
            let id = format["format_id"] as? String ?? "?"
            let ext = format["ext"] as? String ?? "bin"
            let dest = documents.appending(path: "stream-\(id).\(ext)")
            try? FileManager.default.removeItem(at: dest)
            var headers = format["http_headers"] as? [String: String] ?? [:]
            let userAgent = headers.removeValue(forKey: "User-Agent")
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpAdditionalHeaders = headers
            guard let url = URL(string: format["url"] as? String ?? "") else {
                throw SpikeError(description: "format \(id) has no URL")
            }
            say("downloading \(id).\(ext)")
            let download = SegmentedDownload(
                url: url, destination: dest, connections: 4,
                configuration: configuration, userAgent: userAgent)
            let stats = try await download.run()
            result["download_\(id)"] = [
                "ext": ext, "bytes": stats.bytes, "seconds": stats.seconds,
                "connections": stats.connections, "retries": stats.retries,
                "expected_filesize": format["filesize"] ?? NSNull(),
            ] as [String: Any]
            files.append(dest)
        }

        if UserDefaults.standard.object(forKey: "fixup") as? String != "NO" {
            for file in files {
                let patches = try DashFixup.zeroDeclaredDurations(of: file)
                result["fixup_\(file.lastPathComponent)"] = patches.map(\.description)
            }
        } else {
            result["fixup"] = "skipped"
        }
        for file in files {
            result["avfoundation_duration_\(file.lastPathComponent)"] = try await AVURLAsset(url: file).load(.duration).seconds
        }

        say("muxing")
        let output = documents.appending(path: "muxed.mp4")
        try? FileManager.default.removeItem(at: output)
        let clock = ContinuousClock()
        let started = clock.now
        try await mux(video: files[0], audio: files[1], to: output)
        result["mux_seconds"] = (clock.now - started).seconds
        result["muxed_bytes"] = try FileManager.default.attributesOfItem(atPath: output.path)[.size] ?? 0
        result["inputs_bytes"] = try files.reduce(0) {
            $0 + ((try FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? Int) ?? 0)
        }

        say("checking playback")
        result.merge(try await verify(output)) { $1 }
        return result
    }

    private static func mux(video: URL, audio: URL, to output: URL) async throws {
        let composition = AVMutableComposition()
        for (source, type) in [(video, AVMediaType.video), (audio, .audio)] {
            let asset = AVURLAsset(url: source)
            guard let track = try await asset.loadTracks(withMediaType: type).first,
                  let target = composition.addMutableTrack(
                      withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw SpikeError(description: "no \(type.rawValue) track in \(source.lastPathComponent)") }
            let range = try await track.load(.timeRange)
            try target.insertTimeRange(range, of: track, at: .zero)
            if type == .video {
                target.preferredTransform = try await track.load(.preferredTransform)
            }
        }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw SpikeError(description: "no passthrough export session")
        }
        try await export.export(to: output, as: .mp4)
    }

    private static func verify(_ file: URL) async throws -> [String: Any] {
        let asset = AVURLAsset(url: file)
        let duration = try await asset.load(.duration).seconds
        var codecs: [String] = []
        for track in try await asset.load(.tracks) {
            for description in try await track.load(.formatDescriptions) {
                let fourCC = CMFormatDescriptionGetMediaSubType(description)
                let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((fourCC >> $0) & 0xff))) }
                codecs.append("\(track.mediaType.rawValue):\(String(chars))")
            }
        }
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        for _ in 0..<100 where item.status == .unknown {
            try await Task.sleep(for: .milliseconds(100))
        }
        let status = item.status
        player.play()
        try await Task.sleep(for: .seconds(3))
        let position = player.currentTime().seconds
        player.pause()
        return [
            "muxed_duration": duration,
            "tracks": codecs,
            "player_status": status == .readyToPlay ? "readyToPlay" : status == .failed ? "failed: \(item.error.map { "\($0)" } ?? "")" : "unknown",
            "played_seconds_after_3s": position,
        ]
    }

    private static func writeJSON(_ object: [String: Any], to url: URL) {
        do {
            let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url, options: .atomic)
        } catch {
            FileHandle.standardError.write(Data("spike: could not write \(url.lastPathComponent): \(error)\n".utf8))
        }
    }
}

private extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
