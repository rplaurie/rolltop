import AppKit
import RolltopNotes
import SwiftUI

@main
struct RolltopApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        // One window: every view of the notes shares one open note and one draft.
        Window("Rolltop", id: "main") {
            RootView(app: appDelegate.app)
        }
        .defaultSize(width: 1100, height: 720)
        .commands {
            NotesCommands(app: appDelegate.app)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let app = AppModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when run as a bare executable (`swift run`) rather than from Rolltop.app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        app.open()
    }

    func applicationWillResignActive(_ notification: Notification) {
        app.notes?.save()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        saveBeforeClosing(app.notes) ? .terminateNow : .terminateCancel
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
