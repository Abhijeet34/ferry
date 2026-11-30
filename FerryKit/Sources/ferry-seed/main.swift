import FerryTorrent
import Foundation

// A test-only seeder for scripts/uitest.sh: makes a file of random bytes, seeds it on loopback
// with discovery off, and prints a magnet link whose x.pe hint points at it. Runs until killed.
// With a file count above 1, <name> is a folder of that many files sharing the MiB, for the
// file chooser. Usage: ferry-seed <folder> <name> <MiB> [upload bytes a second] [files]
let arguments = CommandLine.arguments
guard arguments.count >= 4, let mib = Int(arguments[3]) else {
    FileHandle.standardError.write(Data("usage: ferry-seed <folder> <name> <MiB> [upload bytes a second] [files]\n".utf8))
    exit(2)
}
let folder = URL(fileURLWithPath: arguments[1], isDirectory: true)
let file = folder.appending(path: arguments[2])
let count = arguments.count > 5 ? max(1, Int(arguments[5]) ?? 1) : 1

func randomBytes(_ count: Int) -> Data {
    var bytes = Data(count: count)
    bytes.withUnsafeMutableBytes { buffer in
        var rng = SystemRandomNumberGenerator()
        for i in stride(from: 0, to: buffer.count, by: 8) {
            withUnsafeBytes(of: rng.next() as UInt64) { word in
                for j in 0..<min(8, buffer.count - i) { buffer[i + j] = word[j] }
            }
        }
    }
    return bytes
}

do {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    if count == 1 {
        try randomBytes(mib << 20).write(to: file)
    } else {
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        for part in 1...count { try randomBytes((mib << 20) / count).write(to: file.appending(path: "Part-\(part).bin")) }
    }
    let torrent = folder.appending(path: "seed.torrent")
    try TorrentSession.createTorrent(file: file.path, output: torrent.path)
    let session = try TorrentSession(listen: "127.0.0.1:0", discovery: false)
    // One test's client can still hold its connection when the next test's client arrives from
    // the same address; turned away, that torrent never got its metadata (simulator, 2026-11-30).
    session.allowPeersPerAddress()
    if arguments.count > 4, let upload = Int(arguments[4]) { session.setRateLimits(upload: upload, download: 0) }
    let id = try session.addTorrentFile(torrent.path, savePath: folder.path)
    while session.status(id)?.isSeeding != true { Thread.sleep(forTimeInterval: 0.1) }
    print(try TorrentSession.magnet(forTorrent: torrent.path) + "&x.pe=127.0.0.1:\(session.listenPort)")
    fflush(stdout)
    while true { Thread.sleep(forTimeInterval: 60) }
} catch {
    FileHandle.standardError.write(Data("ferry-seed: \(error)\n".utf8))
    exit(1)
}
