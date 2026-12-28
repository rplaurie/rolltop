import AppKit
import RolltopCore
import RolltopEditor
import RolltopNotes
import SwiftUI

/// The letter window: whom a letter goes to, the letter as it will arrive, and then what
/// became of it. Everything in it grows with the text size of the notes.
struct ComposeWindow: View {
    static let id = "letter"

    private enum Focus: Hashable {
        case field(LetterComposer.Field)
        case mainButton
    }

    @Bindable var composer: LetterComposer
    let account: AccountFlow
    let settings: AppearanceSettings
    /// Asks before text that can't be saved is lost. Returns whether to go on.
    var ask: (_ reason: String) -> Bool = { askToDiscard($0, title: "This letter couldn’t be kept as a note") }
    let close: () -> Void
    @FocusState private var focus: Focus?
    @State private var windowReader = WindowReader.ReaderView()
    @State private var controller = MarkdownEditorController()
    @Environment(\.openWindow) private var openWindow
    @Environment(\.controlActiveState) private var activeState

    private var letters: LettersModel { composer.letters }
    private var font: EditorFont { settings.font }
    private var size: CGFloat { settings.formTextSize }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !letters.hasAccount {
                message("Letters need an account", "With one, people can write to you by your name and address, and only the two of you can read the letters. Your note stays as it is.") {
                    PaperButton(title: "Sign Up…", font: font, size: size) { openAccount(.signUp) }
                    PaperButton(title: "Sign In…", font: font, size: size, isQuiet: true) { openAccount(.signIn) }
                }
            } else {
                switch composer.screen {
                case .writing, .sending: letter
                case .sent:
                    message("Your letter is sent", "“\(composer.sentTo)” gets it when they’re next online. A copy is in Sent.") { done }
                case .waiting(let letter):
                    message("Your letter isn’t sent yet", letters.status(of: letter) + " Until then, it’s at the top of Sent.") {
                        done
                        showSent
                    }
                case .unknown:
                    message("Look in Sent", "Rolltop couldn’t follow what became of your letter. If it isn’t in Sent, it wasn’t sent.") {
                        done
                        showSent
                    }
                }
            }
        }
        .font(Font(font.font(size: size)))
        .foregroundStyle(Color(nsColor: Palette.text))
        .frame(minWidth: min(size * 32, screen.width - 80), maxWidth: .infinity, minHeight: min(size * 36, screen.height - 60), maxHeight: .infinity)
        .background(WindowCloseGuard(mayClose: { composer.stop(confirmDiscard: ask) }))
        .background(WindowReader(view: windowReader, onOpen: startScreen))
        .containerBackground(Color(nsColor: Palette.paper), for: .window)
        .toolbarBackground(.hidden, for: .windowToolbar)
        .onChange(of: composer.generation) { startScreen() }
        .onChange(of: composer.recipient) { startScreen() }
        .onChange(of: composer.screen) { announceScreen() }
        .onChange(of: composer.failureCount) { showFailure() }
        .onChange(of: composer.lockCount) { close() }
        // The note may have changed in the main window.
        .onChange(of: activeState) { if activeState == .key { composer.refresh() } }
    }

    private var screen: CGSize { NSScreen.main?.visibleFrame.size ?? CGSize(width: 1200, height: 800) }

    // MARK: The letter

    @ViewBuilder private var letter: some View {
        VStack(alignment: .leading, spacing: size * 0.8) {
            recipient
            if composer.recipient == .person {
                HStack(alignment: .top, spacing: size * 0.8) {
                    field("Name", .name, text: $composer.name)
                    field("Address", .address, text: $composer.address)
                }
            }
            if letters.needsPassword {
                labelled("Password", .password, hint: "Letters are off on this Mac. The password of your account turns them on.") {
                    SecureField("Password", text: $composer.password, prompt: Text(""))
                        .textContentType(.password)
                }
            }
            PaperNote(
                composer.isTextEditable
                    ? "If you don’t send this, what you type stays as a note."
                    : "It arrives like this, from “\(account.account.signedInName ?? "")”. Your address isn’t in it.",
                font: font, size: size
            )
        }
        .disabled(composer.isSending)
        .padding(.horizontal, size * 1.6)
        .padding(.top, 8)
        .padding(.bottom, size * 0.6)
        MarkdownEditor(
            text: Binding(get: { composer.text }, set: { [generation = composer.generation] in
                composer.edit($0, generation: generation)
            }),
            style: letterStyle,
            controller: controller,
            takesFocus: composer.isTextEditable,
            hasTitle: true,
            isEditable: composer.isTextEditable && !composer.isSending
        )
        .id([composer.generation, composer.isSending ? 1 : 0])
        .overlay(alignment: .top) { line }
        .overlay(alignment: .bottom) { line }
        VStack(alignment: .leading, spacing: size * 0.8) {
            if let failure = composer.saveFailure { PaperWarning("Not saved. \(failure)", size: size) }
            if let failure = composer.failure, !hasField(for: composer.failedField) { PaperWarning(failure, size: size) }
            Text("Once it’s sent, a letter can’t be changed or taken back.")
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: size * 0.8) {
                PaperButton(title: "Send", font: font, size: size) { composer.send() }
                    .focused($focus, equals: .mainButton)
                    .keyboardShortcut(.return)
                    .help("Send (⌘↩)")
                    .disabled(composer.isSending)
                PaperButton(title: composer.isSending ? "Close" : "Don’t Send", font: font, size: size, isQuiet: true, action: leave)
                    .keyboardShortcut(.cancelAction)
                if composer.isSending {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    PaperNote("Sending…", font: font, size: size)
                }
            }
        }
        .padding(.horizontal, size * 1.6)
        .padding(.vertical, size)
    }

    private var line: some View { Color(nsColor: Palette.line).frame(height: 1).accessibilityHidden(true) }

    private var letterStyle: EditorStyle {
        var style = settings.editorStyle
        style.verticalInset = 24
        return style
    }

    @ViewBuilder private var recipient: some View {
        if case .reply(let letter) = composer.source {
            Text(letter.name.isEmpty ? "To whoever wrote the letter" : "To \(letter.name)")
            if composer.failedField == .recipient, let failure = composer.failure { PaperWarning(failure, size: size) }
        } else {
            labelled("To", .recipient) { RecipientMenu(composer: composer) }
        }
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
        case .text, nil: false
        }
    }

    // MARK: Other screens

    private func message(_ title: String, _ text: String, @ViewBuilder buttons: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: size * 1.2) {
            Text(title)
                .font(Font(font.font(.bold, size: (size * 1.6).rounded())))
                .accessibilityAddTraits(.isHeader)
            Text(text).lineSpacing(size * 0.25).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: size * 0.8) { buttons() }
        }
        .padding(size * 2.4)
        .frame(maxWidth: size * 40, maxHeight: .infinity, alignment: .topLeading)
    }

    private var done: some View {
        PaperButton(title: "Done", font: font, size: size, action: leave)
            .focused($focus, equals: .mainButton)
            .keyboardShortcut(.cancelAction)
    }

    private var showSent: some View {
        PaperButton(title: "Show Sent", font: font, size: size, isQuiet: true) {
            composer.showSent()
            openWindow(id: "main")
            leave()
        }
    }

    // MARK: Focus

    private func startScreen() {
        // The fields are there only after this update.
        DispatchQueue.main.async {
            windowReader.turnOffSuggestions()
            // Not while the user types in another window, for example when a slow server
            // answers.
            windowReader.whenKey {
                if composer.isTextEditable, composer.screen == .writing {
                    controller.focus()
                } else {
                    focus = composer.screen == .writing && composer.recipient == .person ? .field(.name) : .mainButton
                }
            }
        }
    }

    private func announceScreen() {
        switch composer.screen {
        case .writing: return
        case .sending: AccessibilityNotification.Announcement("Sending…").post()
        case .sent: AccessibilityNotification.Announcement("Your letter is sent").post()
        case .waiting, .unknown: AccessibilityNotification.Announcement("Your letter isn’t sent yet").post()
        }
        startScreen()
    }

    private func showFailure() {
        guard let failure = composer.failure else { return }
        AccessibilityNotification.Announcement(failure).post()
        DispatchQueue.main.async {
            windowReader.whenKey {
                focus = composer.failedField.flatMap { hasField(for: $0) ? .field($0) : nil } ?? .mainButton
            }
        }
    }

    private func leave() {
        if composer.stop(confirmDiscard: ask) { close() }
    }

    private func openAccount(_ screen: AccountFlow.Screen) {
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

    private static let newPerson = "Someone new, by name and address"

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

/// Asks whether to drop text that can't be saved.
@MainActor
func askToDiscard(_ reason: String, title: String) -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = title
    alert.informativeText = reason
    alert.addButton(withTitle: "Keep Editing")
    alert.addButton(withTitle: "Discard Changes").hasDestructiveAction = true
    return alert.runModal() == .alertSecondButtonReturn
}
