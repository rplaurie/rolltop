import RolltopCore
import RolltopEditor
import RolltopNotes
import SwiftUI

/// The selected folder's notes, or the search results.
///
/// This isn't a `List`, because a click opens a note while the arrow keys only
/// move the highlight, and a `List` reports both as the same change.
struct NoteListView: View {
    let model: NotesModel
    /// The editor's look. The list shares its font and the place of its text.
    let style: EditorStyle
    var focusedPane: FocusState<Pane?>.Binding
    /// Sends a note as a letter. Nil without letters.
    var send: ((UUID) -> Void)?
    /// Decides which dates are "today". Changes at midnight.
    @State private var now = Date.now

    private static let top = "top"
    private var font: EditorFont { style.typeface }

    /// A new list starts at the top. The same one keeps its place.
    private struct Identity: Hashable {
        let item: SidebarItem
        let search: String
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    header
                        .padding(.horizontal, NoteRow.inset)
                        .padding(.top, 56)
                        .padding(.bottom, 20)
                        .id(Self.top)
                    ForEach(model.notes, id: \.id) { note in
                        NoteRow(
                            model: model,
                            note: note,
                            dates: NoteDates(now: now).descriptions(of: note),
                            font: font,
                            isSelected: note.id == model.listSelection,
                            send: send
                        )
                    }
                }
                .frame(maxWidth: style.textWidth + 2 * NoteRow.inset)
                .padding(.horizontal, 24)
                .padding(.bottom, 40)
                .frame(maxWidth: .infinity)
            }
            .id(Identity(item: model.sidebarSelection, search: model.searchText))
            .focusable()
            .focusEffectDisabled()
            .focused(focusedPane, equals: .noteList)
            .onKeyPress(keys: [.upArrow, .downArrow, .return], phases: [.down, .repeat], action: handleKey)
            .onChange(of: model.listSelection) { reveal(in: proxy) }
            .onChange(of: model.openNoteID) { reveal(in: proxy) }
            .onChange(of: model.order) { reveal(in: proxy) }
            .onChange(of: model.renamingID) { old, new in
                // The new name or edited date may have moved the note.
                if new == nil, old == model.listSelection { reveal(in: proxy) }
            }
        }
        .overlay {
            switch EmptyNoteList(model) {
            case .newNoteButton: NewNoteButton(model: model, font: font)
            case .message(let headline, let hint):
                EmptyMessage(headline: headline, hint: hint, font: font).allowsHitTesting(false)
            case nil: EmptyView()
            }
        }
        .background(Color(nsColor: Palette.paper))
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in
            now = .now
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(title)
                .font(Font(font.font(.bold, size: 28)))
                .foregroundStyle(Color(nsColor: Palette.text))
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if model.isListSortable, !model.notes.isEmpty {
                SortMenu(model: model, font: font)
            }
        }
    }

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        // A name being edited needs these keys itself.
        guard model.renamingID == nil, press.modifiers.isDisjoint(with: [.command, .option, .control, .shift]) else {
            return .ignored
        }
        switch press.key {
        case .upArrow: model.moveSelection(by: -1)
        case .downArrow: model.moveSelection(by: 1)
        default:
            guard press.phase == .down, let id = model.listSelection else { return .ignored }
            model.openNote(id)
        }
        return .handled
    }

    /// Scrolls to the highlighted note, only as far as needed to see it.
    private func reveal(in proxy: ScrollViewProxy) {
        guard let id = model.listSelection else { return }
        if id == model.notes.first?.id {
            proxy.scrollTo(Self.top, anchor: .top)
        } else {
            proxy.scrollTo(id)
        }
    }

    private var title: String {
        if model.isSearching { return "Search" }
        switch model.sidebarSelection {
        case .allNotes: return "All Notes"
        case .recentNotes: return "Recent Notes"
        case .folder: return model.selectedFolderTitle
        // `MailboxView` has these.
        case .inbox, .sent: return ""
        }
    }
}

/// What a list says in place of rows.
struct EmptyMessage: View {
    let headline: String
    let hint: String
    let font: EditorFont

    var body: some View {
        VStack(spacing: 8) {
            Text(headline)
                .font(Font(font.font(size: 19)))
                .foregroundStyle(Color(nsColor: Palette.text))
            Text(hint)
                .font(Font(font.font(size: 14)))
                .foregroundStyle(Color(nsColor: Palette.secondaryText))
                .frame(maxWidth: 440)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 48)
    }
}

extension View {
    /// Gives the content of a list row its space and the highlight behind it.
    func paperRow(isSelected: Bool) -> some View { modifier(PaperRow(isSelected: isSelected)) }
}

private struct PaperRow: ViewModifier {
    let isSelected: Bool
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, NoteRow.inset)
            .frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(nsColor: Palette.selection))
                    .opacity(isSelected ? 1 : isHovered ? 0.5 : 0)
            }
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
    }
}

/// A note's title with its dates below it.
struct NoteRow: View {
    static let inset: CGFloat = 16

    let model: NotesModel
    let note: Entry
    let dates: [String]
    let font: EditorFont
    let isSelected: Bool
    let send: ((UUID) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            EditableTitle(model: model, id: note.id, title: note.title)
                .textFieldStyle(.plain)
                .font(Font(font.font(size: 17)))
            if !dates.isEmpty || note.conflictOf != nil {
                HStack(spacing: 16) {
                    if note.conflictOf != nil {
                        Label("Conflict copy", systemImage: "doc.on.doc")
                            .foregroundStyle(Color(nsColor: Palette.text))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Color(nsColor: Palette.warning), in: Capsule())
                            .help("The same note was edited on two Macs at the same time. This is the text that isn’t in it.")
                    }
                    ForEach(dates, id: \.self) { Text($0) }
                }
                .font(Font(font.font(size: 12.5)))
                .foregroundStyle(Color(nsColor: Palette.secondaryText))
                .lineLimit(1)
            }
        }
        .paperRow(isSelected: isSelected)
        .onTapGesture { if model.renamingID != note.id { model.openNote(note.id) } }
        .onDrag { DraggedEntry.provider(for: note.id) } preview: { Text(displayTitle(note.title)).lineLimit(1).padding(8) }
        .contextMenu {
            Button("Open") { model.openNote(note.id) }
            Button("Rename") { model.beginRenaming(note.id) }
            MoveMenu(model: model, noteID: note.id)
            if let send { Button("Send…") { send(note.id) } }
            Button("Delete…", role: .destructive) { model.requestDeletion(of: note.id) }
        }
        .accessibilityElement(children: model.renamingID == note.id ? .contain : .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { model.openNote(note.id) }
    }
}
