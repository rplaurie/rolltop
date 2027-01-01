import AppKit
import RolltopCore
import RolltopEditor
import RolltopNotes
import SwiftUI

@main
struct RolltopApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        // There is always only one of this. It has the lock screen.
        Window("Rolltop", id: RootView.sceneID) {
            RootView(
                app: appDelegate.app,
                settings: appDelegate.settings,
                syncStatus: SyncStatusView(sync: appDelegate.sync, account: appDelegate.account),
                account: appDelegate.account,
                letters: appDelegate.letterParts,
                printer: appDelegate.printer
            )
        }
        .defaultSize(width: 1100, height: 720)
        .commands {
            AboutCommands()
            UpdateCommands(updates: appDelegate.updates)
            NotesCommands(app: appDelegate.app)
            LetterCommands(app: appDelegate.app, parts: appDelegate.letterParts)
            PrintCommands(printer: appDelegate.printer)
            ZoomCommands(settings: appDelegate.settings)
            SortCommands(app: appDelegate.app)
            FocusModeCommands(app: appDelegate.app)
        }
        WindowGroup("Rolltop", id: FurtherWindow.sceneID, for: UUID.self) { $id in
            if let id {
                FurtherWindow(
                    id: id, app: appDelegate.app, settings: appDelegate.settings,
                    syncStatus: SyncStatusView(sync: appDelegate.sync, account: appDelegate.account),
                    letters: appDelegate.letterParts, printer: appDelegate.printer
                )
            }
        }
        // As the first window without its sidebar.
        .defaultSize(width: 890, height: 720)
        // macOS must not keep anything of it, and the notes may be locked at the next launch.
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()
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
            SettingsView(settings: appDelegate.settings, account: appDelegate.account, export: appDelegate.export)
                .background {
                    if #unavailable(macOS 26) { SettingsWindow() }
                }
        }
        // Replace the command on the scene that supplies it, or the menu gets two Settings items.
        .commands {
            if #unavailable(macOS 26) { SettingsCommands() }
            AccountCommands(flow: appDelegate.account, sync: appDelegate.sync, lockNow: appDelegate.lockNow)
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
    /// Has the number of unread letters, too.
    private(set) lazy var letters = LettersModel(app: app, account: account.account) { [client] in
        try? Letters(client: client, vault: $0, session: $1)
    }
    private(set) lazy var letterParts = LetterParts(
        letters: letters, composers: LetterComposers(app: app, letters: letters), account: account
    )
    private(set) lazy var export = ExportModel(app: app, composers: letterParts.composers)
    private(set) lazy var printer = Printer(
        app: app, composers: letterParts.composers, account: account.account, appearance: settings
    )
    private var dockBadge: DockBadge?
    private let network = NetworkWatcher()
    private var isQuitting = false
    private var hasReplied = false
    private var wasWriting = true
    let settings = AppearanceSettings()
    let updates = AppUpdates()

    func applicationWillFinishLaunching(_ notification: Notification) {
        // All tabs would have the same name, as no title of a note may be in a window's.
        NSWindow.allowsAutomaticWindowTabbing = false
        Task.detached(priority: .utility) { EditorFont.registerAll() }
        // Before the first window shows, so it never flashes the other theme.
        settings.applyTheme()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when run as a bare executable (`swift run`) rather than from Rolltop.app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        ZoomCommands.handleKeys(for: settings)
        account.letters = letters
        AccountEvents.connect(app: app, account: account.account, sync: sync, letters: letters, composers: letterParts.composers)
        dockBadge = DockBadge(letters: letters, show: DockIcon(tile: NSApp.dockTile).show)
        startWatchingForSync()
        Task { await account.openNotes() }
        updates?.start()
    }

    /// Call this before the account is restored, which starts the first sync.
    private func startWatchingForSync() {
        network.start { [sync, letters] in
            sync.networkDidChange(isOnline: $0)
            letters.networkDidChange(isOnline: $0)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sync.macDidWake()
                self?.letters.macDidWake()
            }
        }
    }

    /// Closes the notes until the user types the password.
    func lockNow() {
        if let question = account.stopQuestion, !askToStop(question, button: "Lock") { return }
        guard account.canStop, saveBeforeClosing(app), saveBeforeClosing(letterParts.composers) else { return }
        letterParts.composers.stop()
        account.stop()
        do {
            try account.account.lockNow()
            printer.closePanel()
        } catch {
            let alert = NSAlert()
            alert.messageText = "Your notes aren’t locked"
            alert.informativeText = error.message
            alert.runModal()
        }
    }

    func applicationWillResignActive(_ notification: Notification) {
        app.save()
        letterParts.composers.save()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// Installing an update goes through here too: Sparkle asks the app to quit, and installs
    /// nothing while it doesn't.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if updates?.restart.holdsQuit() == true { return .terminateCancel }
        if let question = account.stopQuestion, !askToStop(question, button: "Quit") { return .terminateCancel }
        guard saveBeforeClosing(letterParts.composers), saveBeforeClosing(app) else { return .terminateCancel }
        app.cancelTouchID()
        // Quitting a second time doesn't wait for the server.
        guard sync.hasWorkBeforeQuitting || app.keychain.isChanging, !isQuitting else { return .terminateNow }
        isQuitting = true
        // To the user, the app has quit.
        for window in NSApp.windows where window.isVisible { window.orderOut(nil) }
        Task {
            await sync.finishBeforeQuitting()
            // A change of the lock or the account that has begun, with everything that belongs to it.
            await app.keychain.finish()
            quit()
        }
        // If macOS asks this from the main queue, no task can run there until the app has
        // quit. A timer can. It gives up on the server, but not on the Keychain.
        let limit = SyncModel.quitLimit / .seconds(1) + 0.1
        let timer = Timer(fire: Date(timeIntervalSinceNow: limit), interval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.quitOnceWritten() }
        }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        export.stopBeforeQuitting()
        // If the user has quit a second time meanwhile.
        app.keychain.finishNow()
        updates?.restart.reopenIfReplaced()
    }

    /// The timer calls this again and again. Twice without a write, because the next one of a change
    /// may be about to begin.
    private func quitOnceWritten() {
        let isWriting = app.keychain.isWriting
        if !isWriting, !wasWriting { quit() }
        wasWriting = isWriting
    }

    /// Ends what `terminateLater` began.
    private func quit() {
        guard !hasReplied else { return }
        hasReplied = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }
}

/// Does the next one for all windows.
@MainActor
func saveBeforeClosing(_ app: AppModel) -> Bool { app.allWindows.allSatisfy { saveBeforeClosing($0) } }

/// Saves the open note before its window goes away. If it can't be saved, asks
/// whether to keep editing. Returns whether the window may go.
@MainActor
func saveBeforeClosing(_ notes: NotesModel) -> Bool {
    notes.prepareToClose {
        // Shows which note this is about.
        if notes.isOnScreen { notes.window?.makeKeyAndOrderFront(nil) }
        return askToDiscard($0, title: "This note has changes that couldn’t be saved")
    }
}

/// The same for the letters that the user is writing, and then for one of them.
@MainActor
func saveBeforeClosing(_ composers: LetterComposers) -> Bool { composers.all.allSatisfy { saveBeforeClosing($0) } }

@MainActor
func saveBeforeClosing(_ composer: LetterComposer) -> Bool {
    composer.editor?.finishComposing()
    if composer.save() { return true }
    // Shows which letter this is about.
    if let notes = composer.notes, notes.isOnScreen { notes.window?.makeKeyAndOrderFront(nil) }
    guard askToDiscard(composer.saveFailure ?? "", title: "This letter couldn’t be kept as a draft") else { return false }
    composer.closeWithoutSaving()
    return true
}

/// Asks whether to drop text that can't be saved.
@MainActor
func askToDiscard(_ reason: String, title: String) -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = title
    alert.informativeText = reason
    alert.addButton(withTitle: "Keep Editing")
    alert.addButton(withTitle: "Discard Changes").hasDestructiveAction = true
    return alert.runModal() == .alertSecondButtonReturn
}
