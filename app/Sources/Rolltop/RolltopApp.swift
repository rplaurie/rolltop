import AppKit
import RolltopCore
import RolltopEditor
import RolltopNotes
import SwiftUI

@main
struct RolltopApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        // One window: every view of the notes shares one open note and one draft.
        Window("Rolltop", id: "main") {
            RootView(
                app: appDelegate.app,
                settings: appDelegate.settings,
                focusMode: appDelegate.focusMode,
                syncStatus: SyncStatusView(sync: appDelegate.sync, account: appDelegate.account),
                account: appDelegate.account
            )
        }
        .defaultSize(width: 1100, height: 720)
        .commands {
            AboutCommands()
            AccountCommands(flow: appDelegate.account, sync: appDelegate.sync, lockNow: appDelegate.lockNow)
            NotesCommands(app: appDelegate.app)
            ZoomCommands(settings: appDelegate.settings)
            SortCommands(app: appDelegate.app)
            FocusModeCommands(app: appDelegate.app, focusMode: appDelegate.focusMode)
        }
        Window("Account", id: AccountWindow.id) {
            AccountScene(flow: appDelegate.account, settings: appDelegate.settings)
                .closesWhenLocked(appDelegate.app)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        // It opens only from Settings and the menu, never by itself.
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()
        Settings {
            SettingsView(settings: appDelegate.settings, account: appDelegate.account)
        }
    }
}

/// The account window's contents, which close the window themselves.
private struct AccountScene: View {
    let flow: AccountFlow
    let settings: AppearanceSettings
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        AccountWindow(flow: flow, settings: settings) { dismissWindow(id: AccountWindow.id) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let app = AppModel()
    private let client = AccountClient()
    private(set) lazy var account = AccountFlow(account: AccountModel(app: app, client: client))
    private(set) lazy var sync = SyncModel(app: app, account: account.account, client: client) { [client] in
        try? LiveConnection(client: client, session: $0)
    }
    private let network = NetworkWatcher()
    private var isQuitting = false
    private var hasReplied = false
    let settings = AppearanceSettings()
    let focusMode = FocusMode()

    func applicationWillFinishLaunching(_ notification: Notification) {
        EditorFont.registerAll()
        // Before the first window shows, so it never flashes the other theme.
        settings.applyTheme()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when run as a bare executable (`swift run`) rather than from Rolltop.app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        ZoomCommands.handleKeys(for: settings)
        startWatchingForSync()
        app.open()
        account.restore()
    }

    /// Call this before the account is restored, which starts the first sync.
    private func startWatchingForSync() {
        network.start { [sync] in sync.networkDidChange(isOnline: $0) }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync.macDidWake() }
        }
    }

    /// Closes the notes until the user types the password.
    func lockNow() {
        if let question = account.stopQuestion, !askToStop(question, button: "Lock") { return }
        guard account.canStop, saveBeforeClosing(app.notes) else { return }
        account.stop()
        focusMode.leave()
        do {
            try account.account.lockNow()
        } catch {
            let alert = NSAlert()
            alert.messageText = "Your notes aren’t locked"
            alert.informativeText = error.message
            alert.runModal()
        }
    }

    func applicationWillResignActive(_ notification: Notification) {
        app.notes?.save()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let question = account.stopQuestion, !askToStop(question, button: "Quit") { return .terminateCancel }
        guard saveBeforeClosing(app.notes) else { return .terminateCancel }
        // Quitting a second time doesn't wait.
        guard sync.hasWorkBeforeQuitting, !isQuitting else { return .terminateNow }
        isQuitting = true
        // To the user, the app has quit.
        for window in NSApp.windows where window.isVisible { window.orderOut(nil) }
        Task {
            await sync.finishBeforeQuitting()
            quit()
        }
        // If macOS asks this from the main queue, no task can run there until the app has
        // quit. A timer can.
        let timer = Timer(timeInterval: SyncModel.quitLimit / .seconds(1) + 0.1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.quit() }
        }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
        return .terminateLater
    }

    /// Ends what `terminateLater` began.
    private func quit() {
        guard !hasReplied else { return }
        hasReplied = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }
}

/// Saves the open note before its window goes away. If it can't be saved, asks
/// whether to keep editing. Returns whether the window may go.
@MainActor
func saveBeforeClosing(_ notes: NotesModel?) -> Bool {
    guard let notes else { return true }
    return notes.prepareToClose { reason in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "This note has changes that couldn’t be saved"
        alert.informativeText = reason
        alert.addButton(withTitle: "Keep Editing")
        alert.addButton(withTitle: "Discard Changes").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}
