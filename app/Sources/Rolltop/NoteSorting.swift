import RolltopEditor
import RolltopNotes
import SwiftUI

/// The note list's sort control: what the list is sorted by, with an arrow for
/// the direction.
struct SortMenu: View {
    let model: NotesModel
    let font: EditorFont
    @State private var isHovered = false

    var body: some View {
        Menu {
            SortChoices(model: model)
        } label: {
            Text("\(model.order.key.name) \(Image(systemName: model.order.isAscending ? "arrow.up" : "arrow.down"))")
                .font(Font(font.font(size: 12.5)))
                .foregroundStyle(Color(nsColor: isHovered ? Palette.text : Palette.secondaryText))
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isHovered = $0 }
        .help("Sorted by \(model.order.key.name), \(model.order.directionName)")
        .accessibilityLabel("Sort By")
        .accessibilityValue("\(model.order.key.name), \(model.order.directionName)")
    }
}

/// The View menu's sort items.
struct SortCommands: Commands {
    let app: AppModel

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Menu("Sort By") {
                if let notes = app.frontNotes { SortChoices(model: notes) }
            }
            .disabled(app.frontNotes?.isListSortable != true)
            Divider()
        }
    }
}

/// What notes can be sorted by, with the direction below the current choice.
private struct SortChoices: View {
    let model: NotesModel

    var body: some View {
        ForEach(NoteOrder.Key.allCases) { key in
            let isCurrent = key == model.order.key
            // Not a picker: choosing the current one again reverses the order.
            Toggle(isOn: Binding(get: { isCurrent }, set: { _ in model.sort(by: key) })) {
                Text(key.name)
                if isCurrent { Text(model.order.directionName) }
            }
        }
    }
}
