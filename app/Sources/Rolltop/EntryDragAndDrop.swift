import RolltopNotes
import SwiftUI
import UniformTypeIdentifiers

/// The id of a note or folder being dragged. Only this app sees it. It isn't
/// offered as text, so dropping it in the editor does nothing.
enum DraggedEntry {
    // Stands for "an entry", since only this app sees it. A type of Rolltop's own
    // works only once macOS has registered the app that declares it, which it
    // doesn't for `swift run`. A type for data, such as JSON, would make AppKit
    // offer the row to the Finder as a file.
    static let type = UTType.toDoItem

    static func provider(for id: UUID) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(for: type, visibility: .ownProcess) { completion in
            completion(try? JSONEncoder().encode([id]), nil)
            return nil
        }
        return provider
    }

    /// Reads the id from a drop. Does nothing if the drop is something else.
    static func load(from provider: NSItemProvider, then action: @escaping @MainActor (UUID) -> Void) {
        _ = provider.loadDataRepresentation(for: type) { data, _ in
            guard let data, let id = try? JSONDecoder().decode([UUID].self, from: data).first else { return }
            Task { @MainActor in action(id) }
        }
    }
}

/// Accepts notes and folders dropped on a sidebar row, and highlights the row.
struct EntryDropTarget: ViewModifier {
    let model: NotesModel
    /// Where drops go. Nil is the top level.
    let folder: UUID?
    @State private var isTargeted = false
    private static let rowSpace: CGFloat = 8

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            // Rows have space around their content. Accept drops there too, or
            // there would be gaps between the rows. The negative padding below
            // keeps the row's layout the same.
            .padding(Self.rowSpace)
            .contentShape(Rectangle())
            .background {
                if isTargeted {
                    RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.25))
                }
            }
            .onDrop(of: [DraggedEntry.type], isTargeted: $isTargeted) { providers in
                guard let provider = providers.first else { return false }
                // `move` refuses to put a folder inside itself.
                DraggedEntry.load(from: provider) { model.move($0, to: folder) }
                return true
            }
            .padding(-Self.rowSpace)
    }
}
