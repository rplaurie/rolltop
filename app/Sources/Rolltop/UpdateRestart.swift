import AppKit
import Sparkle

/// Finishes an update when Sparkle doesn't find the open app.
///
/// Sparkle asks macOS whether the app is open. While other apps start or quit, macOS sometimes
/// finds no apps at all for some milliseconds, not even the Finder. Sparkle asks twice:
///
/// - Before it installs. If it finds nothing then, it replaces the app without waiting for it to
///   quit, and doesn't open it again. This class does, once the new version is in place.
/// - After the user has clicked Install and Relaunch, to ask the app to quit. If it finds nothing
///   then, it waits for ever. This class quits the app, and Sparkle does the rest.
///
/// scripts/test-updates.ts tests it in its stand-in app.
@MainActor
class UpdateRestart: NSObject, SPUUpdaterDelegate {
    /// Sparkle is replacing the app, and doesn't know that it is open.
    private var isBeingReplaced = false
    private var hasHeldQuit = false
    private var waitsForQuit = false
    private var reopens = false

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        isBeingReplaced = true
        hasHeldQuit = false
    }

    /// Follows at once if Sparkle knows that the app is open. It asks it to quit some
    /// milliseconds later.
    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        isBeingReplaced = false
        waitsForQuit = true
        Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.waitsForQuit == true { NSApp.terminate(nil) }
            }
        }
    }

    /// The new version is in place, or Sparkle has shown why not. Then this one stays open.
    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        guard isBeingReplaced else { return }
        isBeingReplaced = false
        guard error == nil else { return }
        reopens = true
        // Not from the main queue, where Sparkle calls this: nothing else could run there until
        // the app has quit.
        RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } }
    }

    /// Call this whenever the app is asked to quit. True if it has to stay open for now, because
    /// the new version isn't in place yet. Only once: that is how often Sparkle asks, and the
    /// app must be able to quit even if the installer hangs.
    func holdsQuit() -> Bool {
        waitsForQuit = false
        guard isBeingReplaced, !hasHeldQuit else { return false }
        hasHeldQuit = true
        return true
    }

    /// Call this when nothing can keep the app from quitting any more.
    func reopenIfReplaced() {
        guard reopens else { return }
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = [
            "-c", #"while kill -0 "$0" 2>/dev/null; do sleep 0.1; done; exec /usr/bin/open -n "$1""#,
            String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath,
        ]
        try? shell.run()
    }
}
