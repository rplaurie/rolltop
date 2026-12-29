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
        // The part of the editor that has to be in Objective-C.
        .target(name: "RolltopTextKit", linkerSettings: [.linkedFramework("AppKit")]),
        // The Markdown note editor. Its parsing and editing logic is plain
        // Swift, so RolltopEditorTests covers it without a UI.
        .target(
            name: "RolltopEditor",
            dependencies: ["RolltopTextKit"],
            resources: [
                .copy("Resources/emoji.json"),
                .copy("Resources/gemoji-LICENSE.txt"),
                .copy("Resources/Fonts"),
            ]
        ),
        // The app's view models: the vault's folders and notes, autosave, and
        // opening the vault with its Keychain key.
        .target(name: "RolltopNotes", dependencies: ["RolltopCore", "RolltopEditor"]),
        // Installs updates. The checksum is the one in Sparkle's own Package.swift for that
        // release. After changing it, copy its LICENSE to licences/Sparkle.txt and run
        // `bun run licences`.
        .binaryTarget(
            name: "Sparkle",
            url: "https://github.com/sparkle-project/Sparkle/releases/download/2.11.1/Sparkle-for-Swift-Package-Manager.zip",
            checksum: "a2117a9371eae8058cee212525e16c0613b553ab068e66e70642e3b0a3ef9628"
        ),
        .executableTarget(
            name: "Rolltop",
            dependencies: ["RolltopCore", "RolltopEditor", "RolltopNotes", "Sparkle"],
            // Where scripts/embed-sparkle.sh puts Sparkle.framework.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(
            name: "RolltopCoreTests",
            dependencies: ["RolltopCore"]
        ),
        .testTarget(
            name: "RolltopEditorTests",
            dependencies: ["RolltopEditor", "RolltopTestSupport"]
        ),
        // Stand-ins for the Keychain and the server, and what else several tests need.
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
