import RolltopCore
import RolltopEditor
import RolltopNotes
import SwiftUI

/// The Inbox, Drafts or Sent, in place of the note list. It looks and works like that one, but
/// its rows can't be renamed, and only drafts can be dragged and moved.
///
/// As there, the body must not read what changes often, such as the highlight.
struct MailboxView: View {
    let model: NotesModel
    let parts: LetterParts
    let style: EditorStyle
    var focusedPane: FocusState<Pane?>.Binding
    /// Decides which dates are "today". Changes at midnight.
    @State private var now = Date.now
    @Environment(\.openWindow) private var openWindow

    private static let top = "top"
    private var font: EditorFont { style.typeface }
    private var mailbox: MailboxModel { model.mailbox }
    private var letters: LettersModel { parts.letters }
    private var actions: LetterActions { LetterActions(parts: parts, window: model, openWindow: openWindow) }

    var body: some View {
        let rows = ListedLetters(rows: mailbox.rows, change: mailbox.listChanges)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            Text(title)
                                .font(Font(font.font(.bold, size: 28)))
                                .foregroundStyle(Color(nsColor: Palette.text))
                                .accessibilityAddTraits(.isHeader)
                            Spacer()
                            PaperButton(title: "New", font: font, size: 14) { actions.compose(.blank) }
                                .accessibilityLabel("New Letter")
                                .help("Write a new letter (⌥⌘N)")
                        }
                        ForEach(notices(hasRows: !rows.isEmpty), id: \.self) { NoticeView(notice: $0, actions: actions, font: font) }
                    }
                    .padding(.horizontal, NoteRow.inset)
                    .padding(.top, 56)
                    .padding(.bottom, 20)
                    .id(Self.top)
                    ForEach(rows) { row in
                        LetterRow(row: row, model: model, actions: actions, now: now, font: font)
                    }
                    if rows.isEmpty { empty.padding(.top, 72) }
                }
                .frame(maxWidth: style.textWidth + 2 * NoteRow.inset)
                .padding(.horizontal, 24)
                .padding(.bottom, 40)
                .frame(maxWidth: .infinity)
            }
            .id(mailbox.shown)
            .focusable()
            .focusEffectDisabled()
            .focused(focusedPane, equals: .noteList)
            .onKeyPress(keys: [.upArrow, .downArrow, .return], phases: [.down, .repeat], action: handleKey)
            .background(HighlightReveal(mailbox: mailbox, proxy: proxy, top: Self.top))
        }
        .background(Color(nsColor: Palette.paper))
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in
            now = .now
        }
    }

    private var title: String {
        switch mailbox.shown {
        case .drafts: "Drafts"
        case .sent: "Sent"
        case .inbox, nil: "Inbox"
        }
    }

    /// The empty list explains by itself that sending and receiving need an account.
    private func notices(hasRows: Bool) -> [LettersNotice] {
        let shown: LetterMailbox
        switch mailbox.shown {
        case .inbox: shown = .inbox
        case .sent: shown = .sent
        case .drafts, nil: return []
        }
        return letters.notices(for: shown).filter { hasRows || $0 != .noAccount }
    }

    @ViewBuilder private var empty: some View {
        VStack(spacing: 20) {
            if mailbox.shown == .drafts {
                EmptyMessage(headline: "No drafts", hint: "If you close a letter before you send it, you can finish it here.", font: font)
            } else if !letters.hasAccount {
                EmptyMessage(
                    headline: "Send and receive letters",
                    hint: "You can write a draft now. Sign up or sign in to send and receive letters. Only you and the person you write to can read them.",
                    font: font
                )
                PaperButton(title: "Sign Up…", font: font) { actions.openAccount(.signUp) }
                PaperButton(title: "I already have an account", font: font, size: 14, isQuiet: true) { actions.openAccount(.signIn) }
            } else if mailbox.shown == .sent {
                EmptyMessage(headline: "No letters yet", hint: "Letters you send will be here. To send a copy of a note, open it on your desk and choose Send.", font: font)
            } else {
                EmptyMessage(headline: "No letters yet", hint: "Letters you receive will be here. People can write to you if they know the name and address of your account.", font: font)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.isDisjoint(with: [.command, .option, .control, .shift]) else { return .ignored }
        switch press.key {
        case .upArrow: mailbox.moveSelection(by: -1)
        case .downArrow: mailbox.moveSelection(by: 1)
        default:
            guard press.phase == .down, let id = mailbox.selection else { return .ignored }
            actions.open(id)
        }
        return .handled
    }
}

private struct ListedLetters: ListedRows {
    let rows: [MailboxModel.Row]
    let change: Int
}

/// Keeps the highlighted row in view.
private struct HighlightReveal: View {
    let mailbox: MailboxModel
    let proxy: ScrollViewProxy
    /// The id of what is above the first row.
    let top: String

    var body: some View {
        Color.clear.onChange(of: mailbox.selection) {
            proxy.reveal(mailbox.selection, first: mailbox.rows.first?.id, top: top)
        }
    }
}

/// A letter's title, or how it starts if it has none, with whom it's from or to and its date below it.
private struct LetterRow: View {
    let row: MailboxModel.Row
    let model: NotesModel
    let actions: LetterActions
    /// Decides which dates are "today".
    let now: Date
    let font: EditorFont

    private var mailbox: MailboxModel { model.mailbox }
    private var isSelected: Bool { mailbox.selection == row.id }

    var body: some View {
        // Always one view. With only the `if`, the lazy list makes every row, to count their
        // views, and keeps them all.
        VStack(spacing: 0) {
            if case .draft(let draft) = row { self.draft(draft) } else { letter }
        }
    }

    private func open() { actions.open(row.id) }

    /// As a note's row, because a button can't be dragged.
    private func draft(_ draft: DraftEntry) -> some View {
        content(copyOf: draft.conflictOf)
            .paperRow(isSelected: isSelected)
            .onTapGesture { open() }
            .onDrag { DraggedEntry.provider(for: draft.id) } preview: { Text(row.shownTitle).lineLimit(1).padding(8) }
            .contextMenu {
                Button("Open") { open() }
                Button("Open in New Window") { actions.openInNewWindow(row.id) }
                MoveMenu(model: model, noteID: draft.id)
                LetterButtons(row: row, actions: actions)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { open() }
    }

    private var letter: some View {
        Button { open() } label: { content().paperRow(isSelected: isSelected) }
            .buttonStyle(RowButtonStyle())
            // The arrow keys go through the list.
            .focusable(false)
            .contextMenu {
                Button("Open") { open() }
                Button("Open in New Window") { actions.openInNewWindow(row.id) }
                LetterButtons(row: row, actions: actions)
            }
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func content(copyOf original: UUID? = nil) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if row.isUnread {
                    Circle()
                        .fill(Color(nsColor: Palette.link))
                        .frame(width: 8, height: 8)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 2 }
                        .accessibilityLabel("Unread")
                }
                Text(row.shownTitle)
                    .font(Font(font.font(row.isUnread ? .bold : .regular, size: 17)))
                    .foregroundStyle(Color(nsColor: row.title.isEmpty ? Palette.secondaryText : Palette.text))
                    .lineLimit(1)
            }
            HStack(spacing: 16) {
                if original != nil { ConflictLabel(whatWasEdited: "draft") }
                if let person = person(row) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(person).lineLimit(1)
                        if row.isFirstFromSender { FirstLetterMark(size: 11) }
                    }
                }
                Text(NoteDates(now: now).description(of: row)).lineLimit(1)
            }
            .font(Font(font.font(size: 12.5)))
            .foregroundStyle(Color(nsColor: Palette.secondaryText))
            if case .waiting(let letter) = row {
                Label(actions.parts.letters.status(of: letter), systemImage: "clock")
                    .font(Font(font.font(size: 12.5)))
                    .foregroundStyle(Color(nsColor: Palette.text))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 8)
    }
}

/// Besides the highlight of `paperRow`, a row gets darker as soon as the mouse button is down.
struct RowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background {
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: Palette.text))
                .opacity(configuration.isPressed ? 0.07 : 0)
        }
    }
}

/// What can be done with a letter, for menus and for the open letter.
struct LetterButtons: View {
    let row: MailboxModel.Row
    let actions: LetterActions
    private var mailbox: MailboxModel { actions.window.mailbox }

    var body: some View {
        switch row {
        case .letter(let letter):
            if letter.mailbox == .inbox {
                Button("Reply") { actions.compose(.reply(letter)) }
                Button("Reply in New Window") { actions.composeInNewWindow(.reply(letter)) }
            }
            Button("Delete…", role: .destructive) { mailbox.requestDeletion(of: row) }
        case .draft:
            Button("Delete…", role: .destructive) { mailbox.requestDeletion(of: row) }
        case .waiting(let letter):
            Button("Try Again") { actions.parts.letters.retry(letter.id) }
            if letter.status == .noSuchPerson {
                Button("Change Name or Address…") { actions.compose(.waiting(letter)) }
            }
            Button("Discard…", role: .destructive) { mailbox.requestDeletion(of: row) }
                .disabled(!row.canDelete)
        }
    }
}

/// Something that the user should know about letters, with what to do about it.
private struct NoticeView: View {
    let notice: LettersNotice
    let actions: LetterActions
    let font: EditorFont

    private var letters: LettersModel { actions.parts.letters }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(notice.message)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if hasButtons { HStack(spacing: 8) { buttons } }
        }
        .font(Font(font.font(size: 14)))
        .foregroundStyle(Color(nsColor: Palette.text))
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: notice.isWarning ? Palette.warning : Palette.selection), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
    }

    private var hasButtons: Bool {
        switch notice {
        case .tooManyMacs, .unverified, .unreadable, .tooNew, .tooOld: false
        default: true
        }
    }

    @ViewBuilder private var buttons: some View {
        switch notice {
        case .noAccount, .signedOut:
            Button("Sign In…") { actions.openAccount(.signIn) }
        case .needsPassword:
            Button("Turn On…") { letters.sheet = .turnOn }
        case .keyChanged(_, let index):
            Button("Review…") {
                if letters.keyChanges.indices.contains(index) { letters.sheet = .keyChange(letters.keyChanges[index]) }
            }
        case .addedMacs(let numbers):
            Button(numbers.count == 1 ? "It’s Mine" : "They’re Mine") { letters.dismissAddedMacs() }
            Button("Macs with Letters…") { letters.sheet = .macs }
        case .malformed:
            Button("OK") { letters.dismissMalformed() }
        case .tooManyMacs, .unverified, .unreadable, .tooNew, .tooOld:
            EmptyView()
        }
    }
}

/// Whom a letter is from or to. Nil for a draft that isn't for anyone yet.
func person(_ row: MailboxModel.Row) -> String? {
    guard var name = row.name else { return nil }
    if name.isEmpty { name = "someone without a name" }
    if case .letter(let letter) = row, letter.mailbox == .inbox { return "From \(name)" }
    return "To \(name)"
}
