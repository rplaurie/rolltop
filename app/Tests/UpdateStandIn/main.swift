// The app that scripts/test-updates.ts updates, in place of Rolltop. It has Rolltop's
// settings for Sparkle and quits the way Rolltop does, with Rolltop's own UpdateRestart. But it
// has no windows, and answers Sparkle's questions itself. What happens goes to events.txt beside
// the app, or in the folder that TestFolder in Info.plist names.
import AppKit
import Sparkle

private func setting(_ name: String) -> Bool { Bundle.main.object(forInfoDictionaryKey: name) as? Bool == true }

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
private final class StandIn: UpdateRestart, NSApplicationDelegate, SPUUserDriver {
    /// Sparkle looks for this bundle among the open apps. With another one than its own, the app
    /// looks closed to Sparkle, as any app can for a moment.
    private let bundleToFind = setting("TestLooksClosed") ? Bundle(url: folder.appending(path: "Closed.app"))! : .main
    private lazy var updater = SPUUpdater(
        hostBundle: .main, applicationBundle: bundleToFind, userDriver: self, delegate: self
    )
    /// While this file exists, the app has something that it can't save.
    private var canSave: Bool { !FileManager.default.fileExists(atPath: folder.appending(path: "unsaved").path) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        log("launched \(version) \(ProcessInfo.processInfo.processIdentifier)")
        if setting("TestMissesQuit") {
            NSAppleEventManager.shared().setEventHandler(
                self, andSelector: #selector(missQuit), forEventClass: AEEventClass(kCoreEventClass),
                andEventID: AEEventID(kAEQuitApplication)
            )
        }
        do {
            try updater.start()
        } catch {
            log("failed \(error)")
        }
        // Otherwise it waits for Sparkle to ask whether it may look for updates.
        if setting("TestChecksAtLaunch") {
            updater.checkForUpdatesInBackground()
        }
    }

    @objc private func missQuit() { log("missed") }

    // MARK: Quitting, as in Rolltop's AppDelegate

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !holdsQuit() else {
            log("held")
            return .terminateCancel
        }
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

    func applicationWillTerminate(_ notification: Notification) { reopenIfReplaced() }

    // MARK: SPUUpdaterDelegate

    // The class above adopts the protocol, so Swift doesn't add the name for Objective-C here.
    @objc(updater:didAbortWithError:)
    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        var reasons: [String] = []
        var next: NSError? = error as NSError
        while let error = next {
            reasons.append("\(error.code) \(error.localizedDescription)")
            next = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        log("refused \(reasons.joined(separator: " | "))".replacing("\n", with: " "))
    }

    override func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        super.updater(updater, willInstallUpdate: item)
        // In place of Sparkle, which asks the app to quit if macOS lists it again by now. Here it
        // looks for another bundle.
        if setting("TestLooksClosed") { NSApp.terminate(nil) }
    }

    // MARK: SPUUserDriver, without windows

    func show(_ request: SPUUpdatePermissionRequest) async -> SUUpdatePermissionResponse {
        log("asked")
        return SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false)
    }

    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState) async -> SPUUserUpdateChoice {
        if setting("TestInstalls") { return .install }
        log("offered \(item.versionString)")
        return .dismiss
    }

    func showReadyToInstallAndRelaunch() async -> SPUUserUpdateChoice {
        log("ready")
        return .install
    }

    func showInstallingUpdate(
        withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void
    ) {
        guard !canSave else { return }
        Task {
            while !canSave { try? await Task.sleep(for: .milliseconds(100)) }
            retryTerminatingApplication()
        }
    }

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
    func dismissUpdateInstallation() {}
}

MainActor.assumeIsolated {
    let delegate = StandIn()
    NSApplication.shared.delegate = delegate
    withExtendedLifetime(delegate) { NSApplication.shared.run() }
}
