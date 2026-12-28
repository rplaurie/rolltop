import Foundation

/// Finds the files bundled with this target.
enum EditorResources {
    static let bundle: Bundle = {
        // scripts/bundle-app.sh puts SwiftPM's resource bundle in
        // Contents/Resources. The generated `Bundle.module` looks in the
        // .app's root, where code signing doesn't allow files, and otherwise
        // only at the build machine's own path.
        if let url = Bundle.main.resourceURL?.appendingPathComponent("Rolltop_RolltopEditor.bundle"),
           let bundle = Bundle(url: url) {
            return bundle
        }
        return .module
    }()
}
