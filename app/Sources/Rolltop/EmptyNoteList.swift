import RolltopEditor
import RolltopNotes
import SwiftUI

/// What the note list shows in place of notes.
enum EmptyNoteList: Equatable {
    /// A button that creates the first one.
    case newNoteButton
    case message(headline: String, hint: String)

    /// Nil if the list has notes.
    @MainActor
    init?(_ model: NotesModel) {
        guard model.notes.isEmpty else { return nil }
        if model.isSearching {
            self = .message(headline: "No matches", hint: "No note contains “\(model.searchText)”.")
            return
        }
        switch model.sidebarSelection {
        case .allNotes, .recentNotes, .folder: self = .newNoteButton
        case .inbox: self = .message(headline: "No letters yet", hint: "Letters you receive will be here.")
        case .sent: self = .message(headline: "No letters yet", hint: "Letters you send will be here.")
        }
    }
}

/// Creates a note in the selected folder and opens it, as ⌘N does.
struct NewNoteButton: View {
    let model: NotesModel
    let font: EditorFont

    var body: some View {
        PaperButton(title: "New Note", font: font) { model.createNote(in: model.selectedFolder) }
            .help("New note (⌘N)")
    }
}
