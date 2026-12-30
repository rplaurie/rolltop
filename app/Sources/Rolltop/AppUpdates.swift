import Observation
import Sparkle
import SwiftUI

/// Finds and installs new versions of the app, with Sparkle and its windows.
///
/// The settings are in Info.plist, where scripts/embed-sparkle.sh puts them. Sparkle asks the
/// user before it looks for updates by itself. Installing one quits the app the usual way,
/// through `applicationShouldTerminate`.
@MainActor
@Observable
final class AppUpdates {
    /// False while Sparkle is busy, for example with another check.
    private(set) var canCheck = false
    /// Has to know when the app quits.
    @ObservationIgnored let restart = UpdateRestart()
    @ObservationIgnored private let controller: SPUStandardUpdaterController
    @ObservationIgnored private var observation: NSKeyValueObservation?

    /// Nil if the app was built without a public key for updates, or run without its bundle
    /// (`swift run`).
    init?(info: [String: Any]? = Bundle.main.infoDictionary) {
        guard Self.isSetUp(in: info) else { return nil }
        controller = SPUStandardUpdaterController(
            startingUpdater: false, updaterDelegate: restart, userDriverDelegate: nil
        )
        observation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, change in
            let canCheck = change.newValue ?? false
            // Sparkle changes it on the main thread.
            MainActor.assumeIsolated {
                // Setting it redraws the menu, also to the same value.
                if let self, self.canCheck != canCheck { self.canCheck = canCheck }
            }
        }
    }

    static func isSetUp(in info: [String: Any]?) -> Bool {
        ["SUFeedURL", "SUPublicEDKey"].allSatisfy { (info?[$0] as? String)?.isEmpty == false }
    }

    func start() { controller.startUpdater() }

    func check() { controller.updater.checkForUpdates() }
}

/// “Check for Updates…” below About Rolltop.
struct UpdateCommands: Commands {
    let updates: AppUpdates?

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            if let updates {
                Button("Check for Updates…") { updates.check() }
                    .disabled(!updates.canCheck)
            }
        }
    }
}
