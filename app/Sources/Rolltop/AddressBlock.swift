import AppKit
import RolltopCore
import RolltopEditor
import RolltopNotes
import SwiftUI

/// Whom the letter goes to, above its text like the address on paper: the name, and the address
/// below it on as many lines as it has. It always shows, because a letter can't be taken back.
struct AddressBlock: View {
    private enum Focus: Hashable {
        case contacts, password, signUp
    }

    @Bindable var composer: LetterComposer
    let account: AccountFlow
    let settings: AppearanceSettings
    let style: EditorStyle
    /// The letter's text, which comes after the address.
    let text: MarkdownEditorController
    @State private var name = PrivateTextFieldController()
    @State private var address = PrivateTextFieldController()
    @State private var contactsAnchor = NSView()
    @FocusState private var focus: Focus?
    @Environment(\.openWindow) private var openWindow

    private var letters: LettersModel { composer.letters }
    /// Of everything that isn't part of the letter.
    private var size: CGFloat { min(settings.formTextSize, 20) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if letters.hasAccount {
                recipient
                if composer.asksForPassword { password.padding(.top, size) }
            } else {
                signUp
            }
        }
        .foregroundStyle(Color(nsColor: Palette.text))
        .frame(maxWidth: style.textWidth, alignment: .leading)
        .padding(.horizontal, style.minimumHorizontalInset + 5)
        .padding(.top, 24)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Whom the letter goes to")
        .onAppear {
            text.onBacktab = goBackFromText
            if composer.failure != nil { showFailure() }
        }
        .onChange(of: composer.failureCount) { showFailure() }
    }

    /// Whether a new letter starts here and not in its text.
    static func takesFocus(_ composer: LetterComposer) -> Bool {
        guard composer.letters.hasAccount, composer.recipient == .person else { return false }
        return composer.source == .blank || composer.failedField == .name
    }

    // MARK: Parts

    @ViewBuilder private var recipient: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            if composer.recipient == .person {
                field("Name", .name, $composer.name, name, keys: .init(escape: leave) {
                    address.focus()
                    return true
                } previous: {
                    goToContacts()
                })
                .alignmentGuide(.firstTextBaseline) { _ in style.addressBaseline }
            } else {
                recipientName
            }
            if hasContacts {
                PaperButton(title: "Contacts", font: settings.font, size: LetterBar.size(settings), isQuiet: true, action: showContacts)
                    .focused($focus, equals: .contacts)
                    .help("Choose someone you know")
                    .background(Anchor(view: contactsAnchor))
                    // The word ends where the text does.
                    .padding(.trailing, -LetterBar.size(settings) * 0.5)
                    .disabled(composer.isSending)
            }
        }
        failure(.recipient)
        failure(.name)
        if composer.recipient == .person {
            field("Address", .address, $composer.address, address, hasSeveralLines: true, keys: .init(escape: leave) {
                if composer.asksForPassword { focus = .password } else { text.focus() }
                return true
            } previous: {
                name.focus()
                return true
            })
            failure(.address)
        } else {
            PaperNote(composer.recipient == .sender ? "The letter is an answer to theirs." : "One of your contacts.", font: settings.font, size: size)
        }
    }

    private func field(
        _ label: String, _ id: LetterComposer.Field, _ text: Binding<String>, _ controller: PrivateTextFieldController,
        hasSeveralLines: Bool = false, keys: PrivateTextField.Keys
    ) -> some View {
        PrivateTextField(
            label, text: text, style: style, controller: controller, hasSeveralLines: hasSeveralLines,
            takesFocus: id == .name && Self.takesFocus(composer), isEditable: !composer.isSending,
            failure: composer.failedField == id ? composer.failure : nil, keys: keys
        ) { composer.didEdit(id) }
    }

    /// Someone whose address Rolltop doesn't have, only their account.
    private var recipientName: some View {
        let name = composer.recipientName
        let nobody = composer.recipient == .sender ? "Whoever wrote the letter" : ContactsMenu.nameless
        let mark = name.isEmpty || composer.isRecipientNameConfirmed ? "" : ContactsMenu.unconfirmedMark
        // Others choose their names, so nothing in them is Markdown.
        return Text("\(Text(verbatim: name.isEmpty ? nobody : name))\(Text(verbatim: mark).foregroundStyle(Color(nsColor: Palette.syntax)))")
            .font(Font(style.typeface.font(size: style.textSize)))
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, style.textSize * 0.1)
    }

    private var password: some View {
        PaperField(label: "Password", isFocused: focus == .password, font: settings.font, size: size) {
            SecureField("Password", text: $composer.password, prompt: Text(""))
                .textContentType(.password)
                .focused($focus, equals: .password)
        } failure: {
            failure(.password)
        }
        .font(font)
        .frame(maxWidth: size * 22)
    }

    @ViewBuilder private var signUp: some View {
        Text("You need an account to send letters.").font(font).fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 0) {
            PaperButton(title: "Sign Up…", font: settings.font, size: size, isQuiet: true) { openAccount(.signUp) }
                .focused($focus, equals: .signUp)
            PaperButton(title: "Sign In…", font: settings.font, size: size, isQuiet: true) { openAccount(.signIn) }
        }
        // The words begin where the text does.
        .padding(.leading, -size * 0.5)
    }

    @ViewBuilder private func failure(_ field: LetterComposer.Field) -> some View {
        if composer.failedField == field, let failure = composer.failure {
            PaperWarning(failure, size: size).font(font).padding(.vertical, size * 0.4)
        }
    }

    private var font: Font { Font(settings.font.font(size: size)) }

    // MARK: Contacts

    private var hasContacts: Bool { composer.recipient != .sender && !composer.contacts.isEmpty }

    private func showContacts() {
        let menu = ContactsMenu(composer: composer) { recipient in
            composer.choose(recipient)
            // The fields come and go with this update.
            DispatchQueue.main.async { if recipient == .person { name.focus() } else { text.focus() } }
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: contactsAnchor)
    }

    // MARK: Focus

    private func leave() -> Bool {
        composer.escape()
        return true
    }

    private func goToContacts() -> Bool {
        if hasContacts { focus = .contacts }
        return hasContacts
    }

    private func goBackFromText() -> Bool {
        guard letters.hasAccount else { return false }
        if composer.asksForPassword {
            focus = .password
            return true
        }
        guard composer.recipient == .person else { return goToContacts() }
        address.focus()
        return true
    }

    /// Says what is wrong, and goes there.
    private func showFailure() {
        guard let failure = composer.failure else { return }
        AccessibilityNotification.Announcement(failure).post()
        // The field may be there only after this update.
        DispatchQueue.main.async {
            switch composer.failedField {
            case .recipient, .name:
                if composer.recipient == .person { name.focus() } else { _ = goToContacts() }
            case .address: address.focus()
            case .password: focus = .password
            case .text: text.focus()
            case .account: focus = .signUp
            case nil: break
            }
        }
    }

    private func openAccount(_ screen: AccountFlow.Screen) {
        account.open(screen)
        openWindow(id: AccountWindow.id)
    }
}

/// Where a menu opens.
private struct Anchor: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ view: NSView, context: Context) {}
}

/// Chooses a contact, or someone new by name and address. It's made when it opens, because there
/// can be many.
final class ContactsMenu: NSMenu {
    static let nameless = "Someone without a name"
    static let unconfirmedMark = " (what they call themselves)"

    private let choose: (LetterComposer.Recipient) -> Void

    @MainActor init(composer: LetterComposer, choose: @escaping (LetterComposer.Recipient) -> Void) {
        self.choose = choose
        super.init(title: "Contacts")
        add("Someone New", .person, isChosen: composer.recipient == .person)
        addItem(.separator())
        for contact in composer.contacts {
            let mark = contact.isNameConfirmed || contact.name.isEmpty ? "" : Self.unconfirmedMark
            let recipient = LetterComposer.Recipient.contact(contact.id)
            add(contact.name.isEmpty ? Self.nameless : contact.name + mark, recipient, isChosen: composer.recipient == recipient)
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("Not used") }

    private func add(_ title: String, _ recipient: LetterComposer.Recipient, isChosen: Bool) {
        let item = NSMenuItem(title: title, action: #selector(didChoose(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = recipient
        item.state = isChosen ? .on : .off
        addItem(item)
    }

    @objc private func didChoose(_ item: NSMenuItem) {
        if let recipient = item.representedObject as? LetterComposer.Recipient { choose(recipient) }
    }
}
