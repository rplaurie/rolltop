import AppKit
import RolltopCore
import RolltopEditor
import RolltopNotes
import SwiftUI

/// Asks whom the letter goes to before it's sent, because it can't be taken back.
struct SendPopover: View {
    private enum Focus: Hashable {
        case field(LetterComposer.Field)
        case mainButton
    }

    @Bindable var composer: LetterComposer
    let account: AccountFlow
    let settings: AppearanceSettings
    @FocusState private var focus: Focus?
    @State private var windowReader = WindowReader.ReaderView()
    @Environment(\.openWindow) private var openWindow

    private var letters: LettersModel { composer.letters }
    private var font: EditorFont { settings.font }
    private var size: CGFloat { min(settings.formTextSize, 20) }

    var body: some View {
        VStack(alignment: .leading, spacing: size * 0.8) {
            if letters.hasAccount { form } else { signUp }
        }
        .padding(size * 1.2)
        .frame(width: size * 21, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .font(Font(font.font(size: size)))
        .foregroundStyle(Color(nsColor: Palette.text))
        .background(WindowReader(view: windowReader, onOpen: start))
        .background(Color(nsColor: Palette.paper))
        .onExitCommand { composer.stopAskingToSend() }
        .onChange(of: composer.recipient) { start() }
        .onChange(of: composer.failureCount) { showFailure() }
    }

    @ViewBuilder private var signUp: some View {
        Text("You need an account to send letters.").fixedSize(horizontal: false, vertical: true)
        HStack(spacing: size * 0.8) {
            PaperButton(title: "Sign Up…", font: font, size: size) { openAccount(.signUp) }
                .focused($focus, equals: .mainButton)
            PaperButton(title: "Sign In…", font: font, size: size, isQuiet: true) { openAccount(.signIn) }
        }
    }

    @ViewBuilder private var form: some View {
        Group {
            if composer.recipient == .sender {
                Text(composer.recipientName.isEmpty ? "To whoever wrote the letter" : "To \(composer.recipientName)")
                    .fixedSize(horizontal: false, vertical: true)
                if composer.failedField == .recipient, let failure = composer.failure { PaperWarning(failure, size: size) }
            } else {
                labelled("To", .recipient) { RecipientMenu(composer: composer) }
            }
            if composer.recipient == .person {
                field("Name", .name, text: $composer.name)
                field("Address", .address, text: $composer.address)
            }
            if letters.needsPassword {
                labelled("Password", .password, hint: "Letters are off on this Mac. The password of your account turns them on.") {
                    SecureField("Password", text: $composer.password, prompt: Text("")).textContentType(.password)
                }
            }
        }
        .disabled(composer.isSending)
        if let failure = composer.failure, !hasField(for: composer.failedField) { PaperWarning(failure, size: size) }
        HStack(spacing: size * 0.8) {
            PaperButton(title: "Send", font: font, size: size) { composer.send() }
                .focused($focus, equals: .mainButton)
                .disabled(composer.isSending)
                .background { shortcut }
            if composer.isSending {
                ProgressView().controlSize(.small).accessibilityLabel("Checking the password")
            }
        }
    }

    /// ⌘↩ sends, but not while it's still held down from opening this.
    private var shortcut: some View {
        Button("") {
            if NSApp.currentEvent?.type == .keyDown, NSApp.currentEvent?.isARepeat == true { return }
            composer.send()
        }
        .keyboardShortcut(.return)
        .opacity(0)
        .accessibilityHidden(true)
        .focusable(false)
    }

    // MARK: Fields

    private func field(_ label: String, _ id: LetterComposer.Field, text: Binding<String>) -> some View {
        // Has no content type, so nothing offers to fill it in, and nothing remembers it.
        labelled(label, id) {
            TextField(label, text: text, prompt: Text("")).textContentType(nil).autocorrectionDisabled()
        }
    }

    private func labelled(
        _ label: String, _ id: LetterComposer.Field, hint: String? = nil, @ViewBuilder field: () -> some View
    ) -> some View {
        let field = field()
        return PaperField(label: label, hint: hint, isFocused: focus == .field(id), font: font, size: size) {
            field.focused($focus, equals: .field(id))
        } failure: {
            if composer.failedField == id, let failure = composer.failure { PaperWarning(failure, size: size) }
        }
    }

    /// Whether the field shows its own failure.
    private func hasField(for field: LetterComposer.Field?) -> Bool {
        switch field {
        case .recipient: true
        case .name, .address: composer.recipient == .person
        case .password: letters.needsPassword
        case nil: false
        }
    }

    // MARK: Focus

    private func start() {
        // The fields are there only after this update.
        DispatchQueue.main.async {
            windowReader.turnOffSuggestions()
            focus = firstField
        }
    }

    /// The first one that still needs something.
    private var firstField: Focus {
        guard letters.hasAccount else { return .mainButton }
        if composer.failure != nil, let field = composer.failedField, hasField(for: field) { return .field(field) }
        if composer.recipient == .person { return .field(composer.name.isEmpty || !composer.address.isEmpty ? .name : .address) }
        if letters.needsPassword { return .field(.password) }
        return composer.recipient == .sender ? .mainButton : .field(.recipient)
    }

    private func showFailure() {
        guard let failure = composer.failure else { return }
        AccessibilityNotification.Announcement(failure).post()
        start()
    }

    private func openAccount(_ screen: AccountFlow.Screen) {
        composer.stopAskingToSend()
        account.open(screen)
        openWindow(id: AccountWindow.id)
    }
}

/// Chooses a contact, or someone new by name and address. The arrow keys change it too, as
/// in the system's own pop-up buttons, and Tab always reaches it.
private struct RecipientMenu: View {
    @Bindable var composer: LetterComposer

    var body: some View {
        Menu {
            Picker("To", selection: $composer.recipient) {
                Text(Self.newPerson).tag(LetterComposer.Recipient.person)
                if !composer.contacts.isEmpty { Divider() }
                ForEach(composer.contacts, id: \.id) { Text(Self.title(of: $0)).tag(LetterComposer.Recipient.contact($0.id)) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack {
                Text(title).lineLimit(1)
                Spacer()
                Image(systemName: "chevron.up.chevron.down")
                    .foregroundStyle(Color(nsColor: Palette.secondaryText))
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("To")
        .accessibilityValue(title)
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
            let all = [.person] + composer.contacts.map { LetterComposer.Recipient.contact($0.id) }
            let index = (all.firstIndex(of: composer.recipient) ?? 0) + (press.key == .upArrow ? -1 : 1)
            if all.indices.contains(index) { composer.recipient = all[index] }
            return .handled
        }
    }

    private static let newPerson = "Someone new"

    private var title: String {
        guard case .contact(let id) = composer.recipient, let contact = composer.contacts.first(where: { $0.id == id }) else {
            return Self.newPerson
        }
        return Self.title(of: contact)
    }

    private static func title(of contact: Contact) -> String {
        if contact.name.isEmpty { return "Someone without a name" }
        return contact.isNameConfirmed ? contact.name : "\(contact.name) (what they call themselves)"
    }
}
