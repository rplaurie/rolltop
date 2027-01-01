import AppKit
import RolltopEditor
import RolltopNotes
import SwiftUI

/// What "Open in New Window" and "Reply in New Window" open. It can do all that the first window does.
/// It closes when the notes are locked, and never opens by itself.
struct FurtherWindow: View {
    /// The id of the scene. Its value is the id of a window, which says nothing about the note.
    static let sceneID = "notes"

    let id: UUID
    let app: AppModel
    let settings: AppearanceSettings
    let syncStatus: SyncStatusView
    let letters: LetterParts
    let printer: Printer
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let notes = app.notes(inWindow: id)
        ZStack {
            // Alone while the notes move to another key, or the window closes.
            Color(nsColor: Palette.paper)
            if let notes {
                MainWindow(
                    model: notes, settings: settings, focusMode: notes.focusMode, syncStatus: syncStatus, letters: letters,
                    openInNewWindow: { openNote($0, from: notes, in: app, openWindow) }
                )
                .id(notes.id)
            }
        }
        .background(WindowLink(notes: notes) { app.windowDidClose($0) })
        .background(WindowRestoration(isAllowed: false))
        .overlay(alignment: .bottom) { PrintProgress(printer: printer, window: id) }
        .onChange(of: app.otherWindows[id] == nil, initial: true) {
            guard app.otherWindows[id] == nil else { return }
            // The lock screen is in the first window. Without any window, the app would quit.
            if app.notes == nil { openWindow(id: RootView.sceneID) }
            dismiss()
        }
        // It was only for a letter, which is sent or closed.
        .onChange(of: notes?.isDone == true) {
            guard let notes, notes.isDone else { return }
            // The app would quit without any window, and the letter might still be on its way.
            if app.allWindows.contains(where: { $0 !== notes && $0.isOnScreen }) { dismiss() } else { notes.stayOpen() }
        }
    }
}

/// Opens a note in a window of its own, in front of the others. If it's open already, its window
/// comes to the front.
@MainActor
func openNote(_ note: UUID, from window: NotesModel, in app: AppModel, _ openWindow: OpenWindowAction) {
    if let id = app.addWindow(showing: note, from: window) { openWindow(id: FurtherWindow.sceneID, value: id) }
}

/// Tells the notes which window shows them, and when that comes to the front or closes.
struct WindowLink: NSViewRepresentable {
    /// Nil while the window shows none.
    let notes: NotesModel?
    /// Called when the window has opened, also if it was closed before.
    var didOpen: () -> Void = {}
    let didClose: (NotesModel) -> Void

    init(notes: NotesModel?, didOpen: @escaping () -> Void = {}, didClose: @escaping (NotesModel) -> Void) {
        self.notes = notes
        self.didOpen = didOpen
        self.didClose = didClose
    }

    func makeNSView(context: Context) -> LinkView { LinkView() }

    func updateNSView(_ view: LinkView, context: Context) {
        view.didOpen = didOpen
        view.didClose = didClose
        guard view.notes !== notes else { return }
        view.notes = notes
        view.connect()
    }

    final class LinkView: NSView {
        weak var notes: NotesModel?
        var didOpen: () -> Void = {}
        var didClose: (NotesModel) -> Void = { _ in }
        private var observers: [any NSObjectProtocol] = []
        private var visibility: NSKeyValueObservation?
        private var isClosed = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            visibility = nil
            guard let window else { return }
            func observe(_ name: Notification.Name, _ action: @escaping @MainActor (LinkView) -> Void) {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: nil) { [weak self] _ in
                    MainActor.assumeIsolated { if let self { action(self) } }
                })
            }
            observe(NSWindow.didBecomeMainNotification) { $0.notes?.windowDidComeToFront() }
            observe(NSWindow.didBecomeKeyNotification) { $0.notes?.windowDidComeToFront() }
            observe(NSWindow.willCloseNotification) { view in
                view.isClosed = true
                if let notes = view.notes { view.didClose(notes) }
            }
            // SwiftUI keeps a closed window, and can show it again.
            visibility = window.observe(\.isVisible) { [weak self] window, _ in
                MainActor.assumeIsolated {
                    guard let self, self.isClosed, window.isVisible else { return }
                    self.isClosed = false
                    self.notes?.windowDidOpen(window)
                    self.didOpen()
                }
            }
            connect()
        }

        func connect() {
            guard let window, let notes, !isClosed else { return }
            notes.windowDidOpen(window)
            if window.isKeyWindow || window.isMainWindow { notes.windowDidComeToFront() }
        }
    }
}
