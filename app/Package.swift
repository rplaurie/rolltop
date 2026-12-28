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
            // Security: the Rust core asks macOS whether to trust a server.
            linkerSettings: [.unsafeFlags(["-L", rustLibDir]), .linkedFramework("Security")]
        ),
        // The Markdown note editor. Its parsing and editing logic is plain
        // Swift, so RolltopEditorTests covers it without a UI.
        .target(
            name: "RolltopEditor",
            resources: [
                .copy("Resources/emoji.json"),
                .copy("Resources/gemoji-LICENSE.txt"),
                .copy("Resources/Fonts"),
            ]
        ),
        // The app's view models: the vault's folders and notes, autosave, and
        // opening the vault with its Keychain key.
        .target(name: "RolltopNotes", dependencies: ["RolltopCore", "RolltopEditor"]),
        .executableTarget(
            name: "Rolltop",
            dependencies: ["RolltopCore", "RolltopEditor", "RolltopNotes"]
        ),
        .testTarget(
            name: "RolltopCoreTests",
            dependencies: ["RolltopCore"]
        ),
        .testTarget(
            name: "RolltopEditorTests",
            dependencies: ["RolltopEditor"]
        ),
        // Stand-ins for the Keychain and the server, for the two below.
        .target(
            name: "RolltopTestSupport",
            dependencies: ["RolltopCore", "RolltopNotes"],
            path: "Tests/RolltopTestSupport"
        ),
        .testTarget(
            name: "RolltopNotesTests",
            dependencies: ["RolltopNotes", "RolltopTestSupport"]
        ),
        .testTarget(
            name: "RolltopTests",
            dependencies: ["Rolltop", "RolltopTestSupport"]
        ),
    ]
)
