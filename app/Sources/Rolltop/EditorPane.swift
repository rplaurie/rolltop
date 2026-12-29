import RolltopEditor
import RolltopNotes
import SwiftUI

/// The open note.
struct EditorPane: View {
    let model: NotesModel
    let noteID: UUID
    let controller: MarkdownEditorController
    let style: EditorStyle
    let placement: EditorPlacement

    var body: some View {
        VStack(spacing: 0) {
            if let failure = model.saveFailure {
                Banner("Not saved. \(failure)", systemImage: "exclamationmark.triangle.fill", isWarning: true) {
                    Button("Try Again") { model.save() }
                }
            }
            if model.isOpenNoteDeleted {
                Banner("This note was deleted on another Mac. If you change it, it comes back.", systemImage: "trash") {
                    Button("Close Note") { model.closeNote() }
                }
            }
            if let original = model.originalOfOpenNote {
                ConflictBanner(model: model, copy: noteID, original: original)
            }
            MarkdownEditor(
                text: Binding(get: { model.text }, set: { [generation = model.editorGeneration] in
                    model.edit(noteID, text: $0, generation: generation)
                }),
                style: style,
                controller: controller,
                takesFocus: !model.isWritingLetter,
                hasTitle: true,
                isEditable: !model.isWritingLetter,
                placement: placement
            )
                // A new editor for each note, so undo can't bring back another
                // note's text.
                .id(model.editorGeneration)
        }
        // Under a letter it's only transparent, and could still take a drop or the keyboard focus.
        .onChange(of: model.isWritingLetter) {
            controller.textView?.isEditable = !model.isWritingLetter
            controller.textView?.isSelectable = !model.isWritingLetter
        }
    }
}

/// Says what a conflict copy is, for as long as it exists.
private struct ConflictBanner: View {
    let model: NotesModel
    let copy: UUID
    let original: UUID

    var body: some View {
        if let title = model.title(of: original).map(displayTitle) {
            Banner(
                "Conflict copy: “\(title)” was edited on two Macs at the same time. This is the text that isn’t in it. Copy what you need, then delete this copy.",
                systemImage: "doc.on.doc"
            ) {
                Button("Open Original") { model.openNote(original) }
                deleteButton
            }
        } else {
            Banner("Conflict copy: a note was edited on two Macs at the same time. The other version has since been deleted.", systemImage: "doc.on.doc") {
                deleteButton
            }
        }
    }

    private var deleteButton: some View {
        Button("Delete Copy…") { model.requestDeletion(of: copy) }
    }
}

/// Stays above the text while what it says is true.
struct Banner<Buttons: View>: View {
    let message: String
    let systemImage: String
    let isWarning: Bool
    let buttons: Buttons

    init(_ message: String, systemImage: String, isWarning: Bool = false, @ViewBuilder buttons: () -> Buttons) {
        self.message = message
        self.systemImage = systemImage
        self.isWarning = isWarning
        self.buttons = buttons()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Label(message, systemImage: systemImage)
                .textSelection(.enabled)
            Spacer()
            buttons
        }
        .font(.callout)
        .foregroundStyle(Color(nsColor: Palette.text))
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(nsColor: isWarning ? Palette.warning : Palette.selection), ignoresSafeAreaEdges: [])
    }
}
