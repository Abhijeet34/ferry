import FerryTorrent
import Foundation

// A test-only seeder for scripts/uitest.sh: makes a file of random bytes, seeds it on loopback
// with discovery off, and prints a magnet link whose x.pe hint points at it. Runs until killed.
// Usage: ferry-seed <folder> <name> <MiB> [upload bytes a second]
let arguments = CommandLine.arguments
guard arguments.count >= 4, let mib = Int(arguments[3]) else {
    FileHandle.standardError.write(Data("usage: ferry-seed <folder> <name> <MiB> [upload bytes a second]\n".utf8))
    exit(2)
}
let folder = URL(fileURLWithPath: arguments[1], isDirectory: true)
let file = folder.appending(path: arguments[2])
do {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var bytes = Data(count: mib << 20)
    bytes.withUnsafeMutableBytes { buffer in
        var rng = SystemRandomNumberGenerator()
        for i in stride(from: 0, to: buffer.count, by: 8) {
            withUnsafeBytes(of: rng.next() as UInt64) { word in
                for j in 0..<min(8, buffer.count - i) { buffer[i + j] = word[j] }
            }
        }
    }
    try bytes.write(to: file)
    let torrent = folder.appending(path: "seed.torrent")
    try TorrentSession.createTorrent(file: file.path, output: torrent.path)
    let session = try TorrentSession(listen: "127.0.0.1:0", discovery: false)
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
