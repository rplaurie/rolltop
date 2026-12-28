// swift-tools-version: 6.0
import Foundation
import PackageDescription

// The Rust static library built by scripts/build-core.sh.
let rustLibDir = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("../core/target/release")
    .standardizedFileURL
    .path

let package = Package(
    name: "Rolltop",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Rolltop", targets: ["Rolltop"]),
    ],
    targets: [
        // Header and modulemap for librolltop_ffi.a.
        .systemLibrary(name: "RolltopCoreFFI"),
        // UniFFI-generated Swift bindings for the Rust core.
        .target(
            name: "RolltopCore",
            dependencies: ["RolltopCoreFFI"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.unsafeFlags(["-L", rustLibDir])]
        ),
        .executableTarget(
            name: "Rolltop",
            dependencies: ["RolltopCore"]
        ),
        .testTarget(
            name: "RolltopCoreTests",
            dependencies: ["RolltopCore"]
        ),
    ]
)
