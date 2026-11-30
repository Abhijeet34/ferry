// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FerryKit",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "FerryKit", targets: ["FerryKit"]),
        // Its own product, so only the app links libtorrent; the Share extension does not.
        .library(name: "FerryTorrent", targets: ["FerryTorrent"]),
    ],
    dependencies: [
        // Exact pin: published 2026-11-01, past the 7-day supply-chain floor on 2026-11-17.
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.12.0"),
    ],
    targets: [
        .target(name: "FerryKit", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        // A test-only helper: a separate process the kill-and-resume test can SIGKILL. No
        // product names it, so the app never builds it.
        .executableTarget(name: "ferry-fetch", dependencies: ["FerryKit"]),
        .testTarget(name: "FerryKitTests", dependencies: ["FerryKit", "ferry-fetch"], resources: [.copy("Fixtures/dash")]),
        // libtorrent 2.0.15 and Boost 1.92.0 behind Ferry's C shim, built by
        // scripts/build-libtorrent.sh from SHA-256-pinned releases (decision 0001).
        .binaryTarget(name: "CFerryLT", path: "Vendor/FerryLT.xcframework"),
        .target(name: "FerryTorrent", dependencies: ["FerryKit", "CFerryLT"]),
        // A test-only seeder scripts/uitest.sh runs for the magnet UI tests; no product names it.
        .executableTarget(name: "ferry-seed", dependencies: ["FerryTorrent"]),
        .testTarget(name: "FerryTorrentTests", dependencies: ["FerryTorrent", "FerryKit"]),
    ]
)
