import RolltopCore
import RolltopEditor
import RolltopNotes
import SwiftUI

/// The selected folder's notes, or the search results.
///
/// This isn't a `List`, because a click opens a note while the arrow keys only
/// move the highlight, and a `List` reports both as the same change.
///
/// Its body goes through all notes, so it must not read what changes often, such as the
/// highlight. The rows and `HighlightReveal` read that themselves.
struct NoteListView: View {
    let model: NotesModel
    /// The editor's look. The list shares its font and the place of its text.
    let style: EditorStyle
    var focusedPane: FocusState<Pane?>.Binding
    /// Sends a note as a letter. Nil without letters.
    var send: ((UUID) -> Void)?
    var openInNewWindow: ((UUID) -> Void)?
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
                    ForEach(ListedNotes(rows: model.notes, change: model.listChanges), id: \.id) { note in
                        NoteRow(model: model, note: note, now: now, font: font, send: send, openInNewWindow: openInNewWindow)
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
            .background(HighlightReveal(model: model, proxy: proxy, top: Self.top))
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

    private var title: String {
        if model.isSearching { return "Search" }
        switch model.sidebarSelection {
        case .allNotes: return "All Notes"
        case .recentNotes: return "Recent Notes"
        case .folder: return model.selectedFolderTitle
        // `MailboxView` has these.
        case .inbox, .drafts, .sent: return ""
        }
    }
}

private struct ListedNotes: ListedRows {
    let rows: [Entry]
    let change: Int
}

/// The rows of a list for `ForEach`. SwiftUI compares them several times for each change, and
/// this makes that a comparison of two numbers.
///
/// Each list has a type of its own for this, because SwiftUI goes through a generic one slower.
protocol ListedRows: RandomAccessCollection, Equatable where Index == Int {
    associatedtype Row
    var rows: [Row] { get }
    /// Goes up with each change of `rows`.
    var change: Int { get }
}

extension ListedRows {
    var startIndex: Int { rows.startIndex }
    var endIndex: Int { rows.endIndex }
    subscript(position: Int) -> Row { rows[position] }

    static func == (a: Self, b: Self) -> Bool { a.change == b.change }
}

/// Keeps the highlighted note in view.
private struct HighlightReveal: View {
    let model: NotesModel
    let proxy: ScrollViewProxy
    /// The id of what is above the first note.
    let top: String

    var body: some View {
        Color.clear
            .onChange(of: model.listSelection) { reveal() }
            .onChange(of: model.openNoteID == nil) { if model.openNoteID == nil { reveal() } }
            .onChange(of: model.order) { reveal() }
            .onChange(of: model.renamingID) { old, new in
                // The new name or edited date may have moved the note.
                if new == nil, old == model.listSelection { reveal() }
            }
    }

    private func reveal() { proxy.reveal(model.listSelection, first: model.notes.first?.id, top: top) }
}

extension ScrollViewProxy {
    /// Scrolls to the highlighted row of a list, only as far as needed to see it. `top` is the id
    /// of what is above the first row.
    func reveal(_ id: UUID?, first: UUID?, top: String) {
        guard let id else { return }
        if id == first { scrollTo(top, anchor: .top) } else { scrollTo(id) }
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

/// Marks a conflict copy in a list.
struct ConflictLabel: View {
    let whatWasEdited: String

    var body: some View {
        Label("Conflict copy", systemImage: "doc.on.doc")
            .foregroundStyle(Color(nsColor: Palette.text))
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Color(nsColor: Palette.warning), in: Capsule())
            .help("The same \(whatWasEdited) was edited on two Macs at the same time. This is the text that isn’t in it.")
    }
}

/// A note's title with its dates below it.
struct NoteRow: View {
    static let inset: CGFloat = 16

    let model: NotesModel
    let note: Entry
    /// Decides which dates are "today".
    let now: Date
    let font: EditorFont
    let send: ((UUID) -> Void)?
    let openInNewWindow: ((UUID) -> Void)?

    var body: some View {
        let isSelected = model.listSelection == note.id
        let dates = NoteDates(now: now).descriptions(of: note)
        VStack(alignment: .leading, spacing: 5) {
            EditableTitle(model: model, id: note.id, title: note.title)
                .textFieldStyle(.plain)
                .font(Font(font.font(size: 17)))
            if !dates.isEmpty || note.conflictOf != nil {
                HStack(spacing: 16) {
                    if note.conflictOf != nil {
                        ConflictLabel(whatWasEdited: "note")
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
            if let openInNewWindow { Button("Open in New Window") { openInNewWindow(note.id) } }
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
