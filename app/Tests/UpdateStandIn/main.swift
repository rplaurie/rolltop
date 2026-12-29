// The app that scripts/test-updates.ts updates, in place of Rolltop. It has Rolltop's
// settings for Sparkle and quits the way Rolltop does, but has no windows and answers
// Sparkle's questions itself. What happens goes to events.txt beside the app, or in the folder
// that TestFolder in Info.plist names.
import AppKit
import Sparkle

private let folder = (Bundle.main.object(forInfoDictionaryKey: "TestFolder") as? String)
    .map { URL(filePath: $0) } ?? Bundle.main.bundleURL.deletingLastPathComponent()

private func log(_ event: String) {
    let file = folder.appending(path: "events.txt")
    if let handle = try? FileHandle(forWritingTo: file) {
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data((event + "\n").utf8))
        try? handle.close()
    }
}

@MainActor
private final class StandIn: NSObject, NSApplicationDelegate, SPUUpdaterDelegate, SPUUserDriver {
    private lazy var updater = SPUUpdater(
        hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: self
    )
    /// While this file exists, the app has something that it can't save.
    private var canSave: Bool { !FileManager.default.fileExists(atPath: folder.appending(path: "unsaved").path) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        log("launched \(version) \(ProcessInfo.processInfo.processIdentifier)")
        do {
            try updater.start()
        } catch {
            log("failed \(error)")
        }
        // Otherwise it waits for Sparkle to ask whether it may look for updates.
        if Bundle.main.object(forInfoDictionaryKey: "TestChecksAtLaunch") as? Bool == true {
            updater.checkForUpdatesInBackground()
        }
    }

    // MARK: Quitting, as in Rolltop's AppDelegate

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard canSave else {
            log("stayed open")
            return .terminateCancel
        }
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            log("saved")
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: SPUUpdaterDelegate

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        var reasons: [String] = []
        var next: NSError? = error as NSError
        while let error = next {
            reasons.append("\(error.code) \(error.localizedDescription)")
            next = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        log("refused \(reasons.joined(separator: " | "))".replacing("\n", with: " "))
    }

    func updater(
        _ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock install: @escaping () -> Void
    ) -> Bool {
        log("ready \(item.versionString)")
        install()
        if !canSave {
            Task {
                while !canSave { try? await Task.sleep(for: .milliseconds(100)) }
                install()
            }
        }
        return true
    }

    // MARK: SPUUserDriver, without windows

    func show(_ request: SPUUpdatePermissionRequest) async -> SUUpdatePermissionResponse {
        log("asked")
        return SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false)
    }

    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState) async -> SPUUserUpdateChoice {
        log("offered \(item.versionString)")
        return .dismiss
    }

    func showReadyToInstallAndRelaunch() async -> SPUUserUpdateChoice { .dismiss }
    func showUpdateNotFoundWithError(_ error: any Error) async {}
    func showUpdaterError(_ error: any Error) async {}
    func showUpdateInstalledAndRelaunched(_ relaunched: Bool) async {}
    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {}
    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}
    func showDownloadInitiated(cancellation: @escaping () -> Void) {}
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
    func showDownloadDidReceiveData(ofLength length: UInt64) {}
    func showDownloadDidStartExtractingUpdate() {}
    func showExtractionReceivedProgress(_ progress: Double) {}
    func showInstallingUpdate(
        withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void
    ) {}
    func dismissUpdateInstallation() {}
}

MainActor.assumeIsolated {
    let delegate = StandIn()
    NSApplication.shared.delegate = delegate
    withExtendedLifetime(delegate) { NSApplication.shared.run() }
}
