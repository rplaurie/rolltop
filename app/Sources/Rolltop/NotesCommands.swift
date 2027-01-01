import AppKit
import RolltopNotes
import SwiftUI

/// The View menu's focus mode item.
struct FocusModeCommands: Commands {
    let app: AppModel

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Button(app.frontNotes?.focusMode.isOn == true ? "Leave Focus Mode" : "Enter Focus Mode") {
                app.frontNotes?.focusMode.toggle()
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            // There has to be a text to focus on, and a letter needs more than that.
            .disabled(app.frontNotes?.openNoteID == nil || app.frontNotes?.isWritingLetter == true)
            Divider()
        }
    }
}

/// These are about the window in front.
struct NotesCommands: Commands {
    let app: AppModel

    var body: some Commands {
        // macOS has a command only for the sidebars that it draws itself.
        CommandGroup(replacing: .sidebar) {
            Button(app.frontNotes?.sidebar.isShown == false ? "Show Sidebar" : "Hide Sidebar") {
                app.frontNotes?.sidebar.isShown.toggle()
            }
            .keyboardShortcut("s", modifiers: [.command, .control])
            .disabled(app.frontNotes == nil)
            Divider()
        }
        CommandGroup(replacing: .newItem) {
            Button("New Note") { app.frontNotes.map { $0.createNote(in: $0.selectedFolder) } }
                .keyboardShortcut("n")
                .disabled(app.frontNotes == nil)
            Button("New Folder") { app.frontNotes.map { $0.createFolder(in: $0.selectedFolder) } }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(app.frontNotes == nil)
            Divider()
            if let notes = app.frontNotes, notes.isWritingLetter {
                Button("Close Letter") { _ = notes.leaveLetter?() }
                    .keyboardShortcut("[")
            } else if let notes = app.frontNotes, notes.isLetterOpen {
                Button("Close Letter") { notes.mailbox.closeLetter() }
                    .keyboardShortcut("[")
            } else {
                Button("Close Note") { app.frontNotes?.closeNote() }
                    .keyboardShortcut("[")
                    .disabled(app.frontNotes?.openNoteID == nil)
            }
            if let notes = app.frontNotes, let target = notes.moveTarget {
                MoveMenu(model: notes, noteID: target)
            } else {
                Menu("Move to") {}.disabled(true)
            }
            Button(deletionTitle, action: delete)
                // A menu item keeps its keys from the text even while it's disabled.
                .keyboardShortcut(app.frontNotes?.isWritingLetter == true ? nil : KeyboardShortcut(.delete))
                .disabled(app.frontNotes?.letterTarget?.canDelete != true && app.frontNotes?.deletionTarget == nil)
        }
        // There is no help book.
        CommandGroup(replacing: .help) {}
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Search Notes") { app.frontNotes?.focusSearch() }
                .keyboardShortcut("f")
                .disabled(app.frontNotes == nil)
        }
    }

    private var deletionTitle: String {
        switch app.frontNotes?.letterTarget {
        case .letter: "Delete Letter…"
        case .draft: "Delete Draft…"
        case .waiting: "Discard Letter…"
        case nil: app.frontNotes?.isDeletionTargetFolder == true ? "Delete Folder…" : "Delete Note…"
        }
    }

    private func delete() {
        // While the user is typing, ⌘⌫ keeps its usual meaning in text: delete
        // to the start of the line. Choosing the menu item always means the note.
        if NSApp.currentEvent?.type == .keyDown, let textView = NSApp.keyWindow?.firstResponder as? NSTextView, textView.isEditable {
            textView.doCommand(by: #selector(NSResponder.deleteToBeginningOfLine(_:)))
            return
        }
        if let notes = app.frontNotes, let letter = notes.letterTarget {
            notes.mailbox.requestDeletion(of: letter)
        } else if let notes = app.frontNotes, let target = notes.deletionTarget { notes.requestDeletion(of: target) }
    }
}
