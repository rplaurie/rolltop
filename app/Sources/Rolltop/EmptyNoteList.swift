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
    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    var body: some View {
        Button("New Note", action: create)
            .buttonStyle(PaperButtonStyle(font: font, isHovered: isHovered, isFocused: isFocused))
            .onHover { isHovered = $0 }
            // Otherwise Tab stops here only with the system's keyboard navigation on.
            // The focus is then around the button, which doesn't get the keys itself.
            .focusable()
            .focused($isFocused)
            .focusEffectDisabled()
            .onKeyPress(keys: [.space, .return], phases: .down) { _ in
                create()
                return .handled
            }
            .help("New note (⌘N)")
    }

    private func create() { model.createNote(in: model.selectedFolder) }
}

/// Text on the note list's highlight colour. The fill gets stronger under the
/// pointer, and again while pressed. The outline is thicker with the keyboard focus.
private struct PaperButtonStyle: ButtonStyle {
    let font: EditorFont
    let isHovered: Bool
    let isFocused: Bool

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10)
        configuration.label
            .font(Font(font.font(size: 17)))
            .foregroundStyle(Color(nsColor: Palette.text))
            .padding(.horizontal, 22)
            .padding(.vertical, 11)
            .background {
                shape.fill(Color(nsColor: Palette.selection))
                shape.fill(Color(nsColor: Palette.text)).opacity(configuration.isPressed ? 0.16 : isHovered ? 0.07 : 0)
                shape.strokeBorder(Color(nsColor: isFocused ? Palette.secondaryText : Palette.line), lineWidth: isFocused ? 2 : 1)
            }
            .contentShape(shape)
    }
}
