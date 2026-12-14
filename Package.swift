// swift-tools-version: 6.2
import PackageDescription

// Layers, each depends only on the ones above it:
//
//   SubzeroCore    pure models and decisions (IP math, policy verdict, process matching,
//                  the byte-level photo GPS scrubber). Foundation and Compression (Brotli
//                  for JPEG XL) only, no side effects, fully unit-testable.
//   SubzeroSystem  macOS adapters: external IP probes, network/sleep monitors,
//                  process scanning and signals, config file storage, photo GPS checks
//                  and copies through ImageIO.
//   SubzeroEngine  UI-free orchestrator (`GuardEngine`): check loop + enforcement.
//                  Talks to the system through injectable protocols.
//   Subzero        the menu bar app (SwiftUI/AppKit), not part of the public API.
//   SubzeroFilter  the content-filter system extension (NEFilterDataProvider), embedded in
//                  the app bundle only by signed builds. Runs as root: kept minimal.
let package = Package(
    name: "Subzero",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .library(name: "SubzeroCore", targets: ["SubzeroCore"]),
        .library(name: "SubzeroSystem", targets: ["SubzeroSystem"]),
        .library(name: "SubzeroEngine", targets: ["SubzeroEngine"]),
        .executable(name: "Subzero", targets: ["Subzero"]),
        .executable(name: "SubzeroFilter", targets: ["SubzeroFilter"]),
    ],
    targets: [
        .target(
            name: "SubzeroCore",
            path: "Sources/SubzeroCore"
        ),
        .target(
            name: "SubzeroSystem",
            dependencies: ["SubzeroCore"],
            path: "Sources/SubzeroSystem"
        ),
        .target(
            name: "SubzeroEngine",
            dependencies: ["SubzeroCore", "SubzeroSystem"],
            path: "Sources/SubzeroEngine"
        ),
        .executableTarget(
            name: "Subzero",
            dependencies: ["SubzeroCore", "SubzeroSystem", "SubzeroEngine"],
            path: "Sources/Subzero"
        ),
        .executableTarget(
            name: "SubzeroFilter",
            dependencies: ["SubzeroCore", "SubzeroSystem"],
            path: "Sources/SubzeroFilter",
            // audit_token_to_pid / audit_token_to_pidversion live in libbsm.
            linkerSettings: [.linkedLibrary("bsm")]
        ),
        .testTarget(
            name: "SubzeroCoreTests",
            dependencies: ["SubzeroCore"],
            path: "Tests/SubzeroCoreTests"
        ),
        .testTarget(
            name: "SubzeroSystemTests",
            dependencies: ["SubzeroCore", "SubzeroSystem"],
            path: "Tests/SubzeroSystemTests",
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "SubzeroEngineTests",
            dependencies: ["SubzeroCore", "SubzeroSystem", "SubzeroEngine"],
            path: "Tests/SubzeroEngineTests"
        ),
        .testTarget(
            name: "SubzeroAppTests",
            dependencies: ["Subzero", "SubzeroSystem"],
            path: "Tests/SubzeroAppTests"
        ),
    ]
)
