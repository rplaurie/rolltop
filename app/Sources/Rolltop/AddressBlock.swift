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
    @State private var ownAddress = PrivateTextFieldController()
    @State private var isInOwnAddress = false
    @State private var isChoosingContact = false
    @FocusState private var focus: Focus?
    @Environment(\.openWindow) private var openWindow

    private var letters: LettersModel { composer.letters }
    /// Of everything that isn't part of the letter.
    private var size: CGFloat { min(settings.formTextSize, 20) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if letters.hasAccount {
                recipient
                if composer.asksForOwnAddress { usersAddress.padding(.top, size) }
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
        .sheet(isPresented: $isChoosingContact) {
            ContactsSheet(contacts: composer.contacts, chosen: chosenContact, settings: settings) { contact in
                isChoosingContact = false
                composer.choose(.contact(contact.id))
                text.focus()
            } close: {
                isChoosingContact = false
            }
        }
    }

    /// Whether a new letter starts here and not in its text.
    static func takesFocus(_ composer: LetterComposer) -> Bool {
        guard composer.letters.hasAccount, composer.recipient == .person else { return false }
        return composer.source == .blank || composer.failedField == .name
    }

    // MARK: Parts

    @ViewBuilder private var recipient: some View {
        let isAnswer = composer.recipient == .sender, baseline = style.addressBaseline
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            if isAnswer {
                recipientName
            } else {
                field("Name", .name, $composer.shownName, name, keys: .init(escape: {
                    if composer.suggestions.isOpen { composer.suggestions.close() } else { composer.escape() }
                    return true
                }, next: {
                    if let contact = composer.suggestions.highlightedContact {
                        composer.choose(.contact(contact.id))
                        text.focus()
                    } else {
                        address.focus()
                    }
                    return true
                }, previous: {
                    goToContacts()
                }, move: {
                    composer.suggestions.move(by: $0)
                }))
                .alignmentGuide(.firstTextBaseline) { _ in baseline }
                .anchorPreference(key: NameFieldBounds.self, value: .bounds) { $0 }
            }
            if hasContacts {
                PaperButton(
                    title: "Contacts", systemImage: "character.book.closed", font: settings.font, size: LetterBar.size(settings), isQuiet: true
                ) { isChoosingContact = true }
                    .focused($focus, equals: .contacts)
                    .help("Choose from your contacts")
                    // The icon ends where the text does.
                    .padding(.trailing, -LetterBar.size(settings) * 0.5)
                    .disabled(composer.isSending)
            }
        }
        failure(.recipient)
        failure(.name)
        if isAnswer {
            if !composer.shownAddress.isEmpty { knownAddress }
            PaperNote("The letter is an answer to theirs.", font: settings.font, size: size)
        } else {
            let placeholder = composer.recipient == .person ? "Address" : Contact.withoutAddress
            field("Address", .address, placeholder: placeholder, $composer.shownAddress, address, hasSeveralLines: true, keys: .init(escape: leave) {
                if composer.asksForOwnAddress { ownAddress.focus() } else { goOnAfterOwnAddress() }
                return true
            } previous: {
                name.focus()
                return true
            })
            .alignmentGuide(.firstTextBaseline) { _ in baseline }
            .contactMark(composer.isInContacts, after: composer.shownAddress.isEmpty ? placeholder : composer.shownAddress, style: style)
            failure(.address)
        }
    }

    /// That of whoever wrote the letter that this one answers.
    private var knownAddress: some View {
        Text(verbatim: composer.shownAddress)
            .font(Font(style.typeface.font(size: style.textSize)))
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contactMark(composer.isInContacts, after: composer.shownAddress, style: style)
            .padding(.vertical, style.textSize * 0.1)
    }

    private func field(
        _ label: String, _ id: LetterComposer.Field, placeholder: String? = nil, _ text: Binding<String>, _ controller: PrivateTextFieldController,
        hasSeveralLines: Bool = false, keys: PrivateTextField.Keys
    ) -> some View {
        PrivateTextField(
            label, placeholder: placeholder, text: text, style: style, controller: controller, hasSeveralLines: hasSeveralLines,
            takesFocus: id == .name && Self.takesFocus(composer), isEditable: !composer.isSending,
            failure: composer.failedField == id ? composer.failure : nil, keys: keys,
            onEndEditing: {
                composer.didEdit(id)
                if id == .name { composer.suggestions.close() }
            }
        )
    }

    /// Whoever wrote the letter that this one answers.
    private var recipientName: some View {
        let name = composer.recipientName
        // Others choose their names, so nothing in them is Markdown.
        return Text(verbatim: name.isEmpty ? "Whoever wrote the letter" : name)
            .font(Font(style.typeface.font(size: style.textSize)))
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, style.textSize * 0.1)
    }

    /// Nothing can learn it or offer it, as in the field for the recipient's address.
    private var usersAddress: some View {
        let style = EditorStyle(typeface: settings.font, textSize: size)
        return PaperField(label: "Your address", isFocused: isInOwnAddress, font: settings.font, size: size) {
            PrivateTextField(
                "Your address", placeholder: "", text: $composer.ownAddress, style: style, controller: ownAddress, hasSeveralLines: true,
                isEditable: !composer.isSending, failure: composer.failedField == .ownAddress ? composer.failure : nil,
                keys: .init(escape: leave, next: {
                    goOnAfterOwnAddress()
                    return true
                }, previous: goBackFromOwnAddress),
                onFocusChange: { isInOwnAddress = $0 }, onEndEditing: { composer.didEdit(.ownAddress) }
            )
        } failure: {
            failure(.ownAddress)
        }
        .font(font)
        .frame(maxWidth: size * 22)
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

    /// Highlighted in the list.
    private var chosenContact: UUID? { if case .contact(let id) = composer.recipient { id } else { nil } }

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
        if composer.asksForOwnAddress {
            ownAddress.focus()
            return true
        }
        return goBackFromOwnAddress()
    }

    private func goBackFromOwnAddress() -> Bool {
        guard composer.recipient != .sender else { return goToContacts() }
        address.focus()
        return true
    }

    private func goOnAfterOwnAddress() {
        if composer.asksForPassword { focus = .password } else { text.focus() }
    }

    /// Says what is wrong, and goes there.
    private func showFailure() {
        guard let failure = composer.failure else { return }
        AccessibilityNotification.Announcement(failure).post()
        // The field may be there only after this update.
        DispatchQueue.main.async {
            switch composer.failedField {
            case .recipient, .name:
                if composer.recipient != .sender { name.focus() } else { _ = goToContacts() }
            case .address: address.focus()
            case .ownAddress: ownAddress.focus()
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

private extension View {
    /// Shows that an address is one of a contact, right after its first line.
    func contactMark(_ isInContacts: Bool, after address: String, style: EditorStyle) -> some View {
        let size = style.textSize * 0.8
        return padding(.trailing, isInContacts ? size * 1.8 : 0)
            .overlay(alignment: .leadingFirstTextBaseline) {
                if isInContacts {
                    HStack(alignment: .firstTextBaseline, spacing: size * 0.5) {
                        Text(verbatim: String(address.prefix { $0 != "\n" }))
                            .font(Font(style.typeface.font(size: style.textSize)))
                            .lineLimit(1)
                            .hidden()
                            .allowsHitTesting(false)
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: size))
                            .foregroundStyle(Color(nsColor: Palette.syntax))
                            .help("In your contacts")
                            .accessibilityLabel("In your contacts")
                    }
                }
            }
    }
}
