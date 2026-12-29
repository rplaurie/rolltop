import AppKit
import RolltopNotes
import SwiftUI

/// The View menu's focus mode item.
struct FocusModeCommands: Commands {
    let app: AppModel
    let focusMode: FocusMode

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Button(focusMode.isOn ? "Leave Focus Mode" : "Enter Focus Mode") {
                focusMode.toggle()
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            // There has to be a text to focus on, and a letter needs more than that.
            .disabled(app.notes?.openNoteID == nil || app.notes?.isWritingLetter == true)
            Divider()
        }
    }
}

struct NotesCommands: Commands {
    let app: AppModel

    var body: some Commands {
        // macOS has a command only for the sidebars that it draws itself.
        CommandGroup(replacing: .sidebar) {
            Button(app.notes?.sidebar.isShown == false ? "Show Sidebar" : "Hide Sidebar") {
                app.notes?.sidebar.isShown.toggle()
            }
            .keyboardShortcut("s", modifiers: [.command, .control])
            .disabled(app.notes == nil)
            Divider()
        }
        CommandGroup(replacing: .newItem) {
            Button("New Note") { app.notes.map { $0.createNote(in: $0.selectedFolder) } }
                .keyboardShortcut("n")
                .disabled(app.notes == nil)
            Button("New Folder") { app.notes.map { $0.createFolder(in: $0.selectedFolder) } }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(app.notes == nil)
            Divider()
            if let notes = app.notes, notes.isWritingLetter {
                Button("Close Letter") { _ = notes.leaveLetter?() }
                    .keyboardShortcut("[")
            } else if let notes = app.notes, notes.isLetterOpen {
                Button("Close Letter") { notes.mailbox.closeLetter() }
                    .keyboardShortcut("[")
            } else {
                Button("Close Note") { app.notes?.closeNote() }
                    .keyboardShortcut("[")
                    .disabled(app.notes?.openNoteID == nil)
            }
            if let notes = app.notes, let target = notes.moveTarget {
                MoveMenu(model: notes, noteID: target)
            } else {
                Menu("Move to") {}.disabled(true)
            }
            Button(deletionTitle, action: delete)
                // A menu item keeps its keys from the text even while it's disabled.
                .keyboardShortcut(app.notes?.isWritingLetter == true ? nil : KeyboardShortcut(.delete))
                .disabled(app.notes?.letterTarget?.canDelete != true && app.notes?.deletionTarget == nil)
        }
        // There is no help book.
        CommandGroup(replacing: .help) {}
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Search Notes") { app.notes?.focusSearch() }
                .keyboardShortcut("f")
                .disabled(app.notes == nil)
        }
    }

    private var deletionTitle: String {
        switch app.notes?.letterTarget {
        case .letter: "Delete Letter…"
        case .draft: "Delete Draft…"
        case .waiting: "Discard Letter…"
        case nil: app.notes?.isDeletionTargetFolder == true ? "Delete Folder…" : "Delete Note…"
        }
    }

    private func delete() {
        // While the user is typing, ⌘⌫ keeps its usual meaning in text: delete
        // to the start of the line. Choosing the menu item always means the note.
        if NSApp.currentEvent?.type == .keyDown, let textView = NSApp.keyWindow?.firstResponder as? NSTextView, textView.isEditable {
            textView.doCommand(by: #selector(NSResponder.deleteToBeginningOfLine(_:)))
            return
        }
        if let notes = app.notes, let letter = notes.letterTarget {
            notes.mailbox.requestDeletion(of: letter)
        } else if let notes = app.notes, let target = notes.deletionTarget { notes.requestDeletion(of: target) }
    }
}
