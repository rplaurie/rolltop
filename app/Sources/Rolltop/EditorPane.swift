import RolltopEditor
import RolltopNotes
import SwiftUI

/// The open note.
struct EditorPane: View {
    let model: NotesModel
    let controller: MarkdownEditorController

    var body: some View {
        VStack(spacing: 0) {
            if let failure = model.saveFailure {
                SaveFailureBanner(reason: failure) { model.save() }
            }
            if let noteID = model.openNoteID {
                MarkdownEditor(text: text(of: noteID), controller: controller, takesFocus: model.editorTakesFocus)
                    // A new editor for each note, so undo can't bring back
                    // another note's text.
                    .id(model.editorGeneration)
            } else {
                Color(nsColor: .textBackgroundColor)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func text(of noteID: UUID) -> Binding<String> {
        Binding(get: { model.text }, set: { model.edit(noteID, text: $0) })
    }
}

/// Stays above the text until it's saved.
private struct SaveFailureBanner: View {
    let reason: String
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Label("Not saved. \(reason)", systemImage: "exclamationmark.triangle.fill")
                .textSelection(.enabled)
            Spacer()
            Button("Try Again", action: retry)
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.orange.opacity(0.18))
    }
}
