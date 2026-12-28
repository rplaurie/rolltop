import AppKit
import RolltopEditor
import RolltopNotes
import SwiftUI

@main
struct RolltopApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        // One window: every view of the notes shares one open note and one draft.
        Window("Rolltop", id: "main") {
            RootView(app: appDelegate.app, settings: appDelegate.settings, focusMode: appDelegate.focusMode)
        }
        .defaultSize(width: 1100, height: 720)
        .commands {
            AboutCommands()
            AccountCommands(flow: appDelegate.account)
            NotesCommands(app: appDelegate.app)
            ZoomCommands(settings: appDelegate.settings)
            SortCommands(app: appDelegate.app)
            FocusModeCommands(app: appDelegate.app, focusMode: appDelegate.focusMode)
        }
        Window("Account", id: AccountWindow.id) {
            AccountScene(flow: appDelegate.account, settings: appDelegate.settings)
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
    private(set) lazy var account = AccountFlow(account: AccountModel(app: app))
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
        app.open()
        account.restore()
    }

    func applicationWillResignActive(_ notification: Notification) {
        app.notes?.save()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let question = account.stopQuestion, !askToStop(question, button: "Quit") { return .terminateCancel }
        return saveBeforeClosing(app.notes) ? .terminateNow : .terminateCancel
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
