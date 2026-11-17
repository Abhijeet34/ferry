// swift-tools-version: 6.2
// Spike only: proves FerryLT.xcframework links for iOS and behaves on macOS.
// Run ./build.sh first; it creates the FerryLT.xcframework symlink used below.
import PackageDescription

let package = Package(
    name: "FerryTorrentSpike",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "FerryTorrent", targets: ["FerryTorrent"]),
        // A dynamic product forces a full link, so unresolved libtorrent symbols fail the iOS build.
        .library(name: "FerryTorrentLinkProbe", type: .dynamic, targets: ["FerryTorrent"]),
    ],
    targets: [
        .binaryTarget(name: "CFerryLT", path: "FerryLT.xcframework"),
        .target(name: "FerryTorrent", dependencies: ["CFerryLT"]),
        .testTarget(name: "FerryTorrentTests", dependencies: ["FerryTorrent"]),
    ]
)
