import RolltopCore
import RolltopEditor
import RolltopNotes
import SwiftUI

extension Contact {
    static let nameless = "Someone without a name"
    static let withoutAddress = "Address not known"
    static let unconfirmedMark = " (what they call themselves)"

    /// Their name, and whether it's only what they call themselves.
    func shownName(font: Font) -> Text {
        // Others choose their names, so nothing in them is Markdown.
        let mark = name.isEmpty || isNameConfirmed ? "" : Self.unconfirmedMark
        return Text("\(Text(verbatim: name.isEmpty ? Self.nameless : name).font(font))\(Text(verbatim: mark).foregroundStyle(Color(nsColor: Palette.secondaryText)))")
    }

    /// For VoiceOver, and for a list with one line for each address.
    var addressInOneLine: String { address?.replacing("\n", with: ", ") ?? Self.withoutAddress }
}

/// The user's contacts, like the pages of an address book: a margin with the letters, and names and
/// addresses on ruled lines. Chooses whom a letter goes to.
struct ContactsSheet: View {
    @State private var list: ContactList
    @State private var search = PrivateTextFieldController()
    let settings: AppearanceSettings
    let choose: (Contact) -> Void
    let close: () -> Void

    private static let top = "top"
    private var font: EditorFont { settings.font }
    private var size: CGFloat { min(settings.formTextSize, 24) }

    init(contacts: [Contact], chosen: UUID?, settings: AppearanceSettings, choose: @escaping (Contact) -> Void, close: @escaping () -> Void) {
        _list = State(initialValue: ContactList(contacts, highlighted: chosen))
        (self.settings, self.choose, self.close) = (settings, choose, close)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Contacts")
                    .font(Font(font.font(.bold, size: (size * 1.4).rounded())))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                PaperButton(title: "Cancel", font: font, size: size, isQuiet: true, action: close)
                    .keyboardShortcut(.cancelAction)
                    // The word ends where the field does.
                    .padding(.trailing, -size * 0.5)
            }
            searchField.padding(.top, size * 0.6).padding(.bottom, size)
            Divider().overlay(Color(nsColor: Palette.line)).padding(.horizontal, -size * 1.5)
            pages.padding(.horizontal, -size * 1.5)
        }
        .padding(.horizontal, size * 1.5)
        .padding(.top, size * 1.5)
        .frame(width: min(size * 30, 640), height: min(size * 38, 720, (NSScreen.main?.visibleFrame.height ?? 800) - 160))
        .foregroundStyle(Color(nsColor: Palette.text))
        .background(Color(nsColor: Palette.paper))
    }

    /// What is typed here is someone's name or address too, so macOS must not learn it.
    private var searchField: some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        return HStack(spacing: size * 0.5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: size * 0.9))
                .foregroundStyle(Color(nsColor: Palette.secondaryText))
                .accessibilityHidden(true)
            PrivateTextField(
                "Search contacts", placeholder: "Search", text: $list.query, style: EditorStyle(typeface: font, textSize: size),
                controller: search, takesFocus: true,
                keys: .init(escape: {
                    close()
                    return true
                }, next: { false }, previous: { false }, move: {
                    list.move(by: $0)
                    return true
                }, submit: chooseHighlighted)
            )
        }
        .padding(.horizontal, size * 0.6)
        .padding(.vertical, size * 0.4)
        .background(Color(nsColor: Palette.panel), in: shape)
        .overlay { shape.strokeBorder(Color(nsColor: Palette.secondaryText), lineWidth: 1) }
    }

    private func chooseHighlighted() -> Bool {
        if let contact = list.contacts.first(where: { $0.id == list.highlighted }) { choose(contact) }
        return true
    }

    @ViewBuilder private var pages: some View {
        let entries = Entries(contacts: list.contacts, change: list.change)
        if entries.isEmpty {
            EmptyMessage(headline: "No contacts found", hint: "Nobody you know has this in their name or address.", font: font)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        Color.clear.frame(height: 1).id(Self.top)
                        ForEach(entries) { entry in
                            ContactRow(entry: entry, list: list, font: font, size: size) { choose(entry.contact) }
                        }
                    }
                }
                .background(Reveal(list: list, proxy: proxy, top: Self.top))
                .background(alignment: .leading) {
                    Rectangle().fill(Color(nsColor: Palette.line)).frame(width: 1).padding(.leading, ContactRow.margin(size))
                }
            }
        }
    }

    /// A contact, with the one above it.
    fileprivate struct Entry: Identifiable {
        let contact: Contact
        let previous: Contact?
        var id: UUID { contact.id }

        /// Only the first contact with a letter shows it.
        var letter: String? {
            let letter = ContactList.letter(of: contact)
            return letter == previous.flatMap(ContactList.letter) ? nil : letter
        }
    }

    private struct Entries: RandomAccessCollection, Equatable {
        let contacts: [Contact]
        let change: Int

        var startIndex: Int { contacts.startIndex }
        var endIndex: Int { contacts.endIndex }
        subscript(position: Int) -> Entry {
            Entry(contact: contacts[position], previous: position > 0 ? contacts[position - 1] : nil)
        }

        static func == (a: Self, b: Self) -> Bool { a.change == b.change }
    }

    /// Keeps the highlighted contact in view.
    private struct Reveal: View {
        let list: ContactList
        let proxy: ScrollViewProxy
        let top: String

        var body: some View {
            Color.clear
                .onAppear { reveal() }
                .onChange(of: list.highlighted) { reveal() }
                .onChange(of: list.change) { if list.highlighted == nil { proxy.scrollTo(top, anchor: .top) } }
        }

        private func reveal() { proxy.reveal(list.highlighted, first: list.contacts.first?.id, top: top) }
    }
}

private struct ContactRow: View {
    let entry: ContactsSheet.Entry
    let list: ContactList
    let font: EditorFont
    let size: CGFloat
    let choose: () -> Void
    @State private var isHovered = false

    /// Where the line is between the letters and the names.
    static func margin(_ size: CGFloat) -> CGFloat { size * 3.2 }

    var body: some View {
        let contact = entry.contact, isHighlighted = list.highlighted == contact.id
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(verbatim: entry.letter ?? "")
                .font(Font(font.font(.bold, size: (size * 1.2).rounded())))
                .foregroundStyle(Color(nsColor: Palette.link))
                .frame(width: Self.margin(size))
                .accessibilityHidden(true)
            Button(action: choose) {
                VStack(alignment: .leading, spacing: size * 0.2) {
                    contact.shownName(font: Font(font.font(.bold, size: size)))
                    Text(verbatim: contact.address ?? Contact.withoutAddress)
                        .foregroundStyle(Color(nsColor: contact.address == nil ? Palette.syntax : Palette.text))
                }
                .font(Font(font.font(size: max(size - 1, 11))))
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, size * 0.8)
                .padding(.vertical, size * 0.6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: Palette.selection).opacity(isHighlighted ? 1 : isHovered ? 0.5 : 0))
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
            }
            .buttonStyle(RowButtonStyle())
            // The arrow keys go through the list.
            .focusable(false)
            .accessibilityAddTraits(isHighlighted ? .isSelected : [])
            .padding(.leading, 1)
        }
        .overlay(alignment: .bottom) { Rectangle().fill(Color(nsColor: Palette.line)).frame(height: 1) }
    }
}

/// Where the name field is, for the list below it. Nil if there is none.
struct NameFieldBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

/// The contacts that fit the name that the user is typing, above the address and the letter, so that
/// neither of them moves. The name field keeps the keyboard focus.
struct SuggestionList: View {
    let composer: LetterComposer
    let settings: AppearanceSettings
    let bounds: Anchor<CGRect>?
    /// Goes on to the letter.
    let didChoose: () -> Void

    var body: some View {
        let suggestions = composer.suggestions
        GeometryReader { geometry in
            if suggestions.isOpen, let bounds {
                let field = geometry[bounds], size = min(settings.formTextSize, 20)
                VStack(spacing: 0) {
                    ForEach(Array(suggestions.contacts.enumerated()), id: \.element.id) { index, contact in
                        row(contact, size: size, isHighlighted: suggestions.highlighted == index)
                    }
                }
                .padding(5)
                .background {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color(nsColor: Palette.panel))
                        .strokeBorder(Color(nsColor: Palette.line))
                        .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
                }
                .frame(width: min(field.width, size * 28))
                .offset(x: field.minX, y: field.maxY + 4)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Contacts with this name")
            }
        }
        .onChange(of: suggestions.highlighted) { announce() }
    }

    private func row(_ contact: Contact, size: CGFloat, isHighlighted: Bool) -> some View {
        let font = settings.font
        return Button {
            composer.choose(.contact(contact.id))
            didChoose()
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                contact.shownName(font: Font(font.font(size: size)))
                Text(verbatim: contact.addressInOneLine).foregroundStyle(Color(nsColor: Palette.secondaryText))
            }
            .font(Font(font.font(size: max(size - 2, 11))))
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: Palette.selection).opacity(isHighlighted ? 1 : 0), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(RowButtonStyle())
        .focusable(false)
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
    }

    /// VoiceOver's focus stays in the name, so say what Return would choose.
    private func announce() {
        let suggestions = composer.suggestions
        guard let contact = suggestions.highlightedContact, let index = suggestions.highlighted else { return }
        let name = contact.name.isEmpty ? Contact.nameless : contact.name + (contact.isNameConfirmed ? "" : Contact.unconfirmedMark)
        AccessibilityNotification.Announcement("\(name), \(contact.addressInOneLine), \(index + 1) of \(suggestions.contacts.count)").post()
    }
}
