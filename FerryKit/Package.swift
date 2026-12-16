// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FerryKit",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "FerryKit", targets: ["FerryKit"]),
    ],
    dependencies: [
        // Exact pin: published 2026-11-30, past the 7-day supply-chain floor on 2026-12-16.
        // App/Sheets.swift's licence list names this version; change both together.
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.12.1"),
    ],
    targets: [
        .target(name: "FerryKit", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        // A test-only helper: a separate process the kill-and-resume test can SIGKILL. No
        // product names it, so the app never builds it.
        .executableTarget(name: "ferry-fetch", dependencies: ["FerryKit"]),
        .testTarget(name: "FerryKitTests", dependencies: ["FerryKit", "ferry-fetch"], resources: [.copy("Fixtures/dash")]),
    ]
)

// Dependabot resolves this manifest in a container with no FerryLT.xcframework, which is
// built and not committed, and SwiftPM refuses a binary target whose file is missing. It
// needs only the dependency list. DEPENDABOT_HOME is set in that container; a check for
// the file instead would be cached by SwiftPM and drop the torrent tests without a word.
if Context.environment["DEPENDABOT_HOME"] == nil {
    package.products.append(
        // Its own product, so only the app links libtorrent; the Share extension does not.
        .library(name: "FerryTorrent", targets: ["FerryTorrent"])
    )
    package.targets += [
        // libtorrent 2.0.15 and Boost 1.92.0 behind Ferry's C shim, built by
        // scripts/build-libtorrent.sh from SHA-256-pinned releases (decision 0001).
        .binaryTarget(name: "CFerryLT", path: "Vendor/FerryLT.xcframework"),
        .target(name: "FerryTorrent", dependencies: ["FerryKit", "CFerryLT"]),
        // A test-only seeder scripts/uitest.sh runs for the magnet UI tests; no product names it.
        .executableTarget(name: "ferry-seed", dependencies: ["FerryTorrent"]),
        .testTarget(name: "FerryTorrentTests", dependencies: ["FerryTorrent", "FerryKit"]),
    ]
}
