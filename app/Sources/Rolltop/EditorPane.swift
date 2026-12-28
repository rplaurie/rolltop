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
                SaveFailureBanner(reason: failure) { model.save() }
            }
            MarkdownEditor(
                text: Binding(get: { model.text }, set: { model.edit(noteID, text: $0) }),
                style: style,
                controller: controller,
                takesFocus: true,
                hasTitle: true,
                placement: placement
            )
                // A new editor for each note, so undo can't bring back another
                // note's text.
                .id(model.editorGeneration)
        }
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
        .foregroundStyle(Color(nsColor: Palette.text))
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(nsColor: Palette.warning), ignoresSafeAreaEdges: [])
    }
}
