import RolltopNotes
import SwiftUI

/// The "Move to" submenu for a note.
struct MoveMenu: View {
    let model: NotesModel
    let noteID: UUID

    var body: some View {
        Menu("Move to") {
            let destinations = model.moveDestinations(for: noteID)
            ForEach(destinations.prefix(1), content: item)
            Divider()
            if destinations.count > 1 {
                ForEach(destinations.dropFirst(), content: item)
                Divider()
            }
            Button("New Folder…") { model.moveToNewFolder(noteID) }
        }
    }

    private func item(for destination: MoveDestination) -> some View {
        // A toggle, because that's what has a checkmark in a menu.
        Toggle(isOn: Binding(get: { destination.isCurrent }, set: { _ in model.move(noteID, to: destination.folder) })) {
            // Menus have no indentation of their own in SwiftUI.
            Text(String(repeating: "\u{2003}", count: destination.indent) + displayTitle(destination.title))
            if let detail = destination.detail {
                Text(String(repeating: "\u{2003}", count: destination.indent) + detail)
            }
        }
        .disabled(destination.isCurrent)
    }
}
