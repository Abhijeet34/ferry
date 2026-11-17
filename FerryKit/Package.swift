// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FerryKit",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "FerryKit", targets: ["FerryKit"]),
    ],
    dependencies: [
        // Exact pin: published 2026-11-01, past the 7-day supply-chain floor on 2026-11-17.
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.12.0"),
    ],
    targets: [
        .target(name: "FerryKit", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "FerryKitTests", dependencies: ["FerryKit"]),
    ]
)
