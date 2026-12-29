import AppKit
import RolltopCore
import RolltopEditor
import RolltopNotes
import SwiftUI

/// Writing a letter, in the main pane: whom it goes to, the letter as it will arrive, and
/// then what became of it. It covers the note or list that it was started from, which is
/// there again once the letter closes. Everything in it grows with the text size of the notes.
struct ComposePane: View {
    private enum Focus: Hashable {
        case field(LetterComposer.Field)
        case mainButton
        /// While the letter goes out, the only one that works.
        case closeButton
    }

    @Bindable var composer: LetterComposer
    let account: AccountFlow
    let settings: AppearanceSettings
    /// The letter's editor, for the toolbar.
    let controller: MarkdownEditorController
    @FocusState private var focus: Focus?
    @State private var windowReader = WindowReader.ReaderView()
    @Environment(\.openWindow) private var openWindow

    private var letters: LettersModel { composer.letters }
    private var style: EditorStyle { settings.editorStyle }
    private var font: EditorFont { settings.font }
    private var size: CGFloat { settings.formTextSize }

    var body: some View {
        GeometryReader { pane in
            // Scrolls only if a small window can't hold it all. The letter scrolls by itself.
            ScrollView {
                screen(isNarrow: pane.size.width < size * 30)
                    .frame(maxWidth: .infinity, minHeight: pane.size.height, alignment: .top)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .font(Font(font.font(size: size)))
        .foregroundStyle(Color(nsColor: Palette.text))
        .background(WindowReader(view: windowReader, onOpen: startScreen))
        .background(Color(nsColor: Palette.paper))
        .onExitCommand { composer.leave() }
        .onAppear {
            controller.onEscape = { [composer] in
                composer.leave()
                return true
            }
        }
        .onChange(of: composer.generation) { startScreen() }
        .onChange(of: composer.recipient) { startScreen() }
        .onChange(of: composer.screen) { announceScreen() }
        .onChange(of: composer.failureCount) { showFailure() }
        .onChange(of: letters.hasAccount) { startScreen() }
        .onChange(of: composer.isSending) {
            // A new editor would forget the undo steps.
            controller.textView?.isEditable = !composer.isSending
            if composer.isSending { startScreen() }
        }
        .alert("This letter couldn’t be kept as a note", isPresented: $composer.isLeavingBlocked) {
            Button("Keep Editing", role: .cancel) {}
            Button("Discard Changes", role: .destructive) { composer.discard() }
        } message: {
            Text(composer.saveFailure ?? "")
        }
    }

    @ViewBuilder private func screen(isNarrow: Bool) -> some View {
        if !letters.hasAccount {
            message("Letters need an account", "With one, people can write to you by your name and address, and only the two of you can read the letters. Your note stays as it is.", isNarrow: isNarrow) {
                PaperButton(title: "Sign Up…", font: font, size: size) { openAccount(.signUp) }
                    .focused($focus, equals: .mainButton)
                PaperButton(title: "Sign In…", font: font, size: size, isQuiet: true) { openAccount(.signIn) }
            }
        } else {
            switch composer.screen {
            case .writing, .sending: letter(isNarrow: isNarrow)
            case .sent:
                message("Your letter is sent", "“\(composer.sentTo)” gets it when they’re next online. A copy is in Sent.", isNarrow: isNarrow) { done }
            case .waiting(let letter):
                message("Your letter isn’t sent yet", letters.status(of: letter) + " Until then, it’s at the top of Sent.", isNarrow: isNarrow) {
                    done
                    showSent
                }
            case .unknown:
                message("Look in Sent", "Rolltop couldn’t follow what became of your letter. If it isn’t in Sent, it wasn’t sent.", isNarrow: isNarrow) {
                    done
                    showSent
                }
            }
        }
    }

    /// Side by side, or below each other in a narrow pane.
    private func row(
        isNarrow: Bool, alignment: VerticalAlignment = .center, @ViewBuilder content: () -> some View
    ) -> some View {
        let layout = isNarrow
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: size * 0.8))
            : AnyLayout(HStackLayout(alignment: alignment, spacing: size * 0.8))
        return layout(content)
    }

    // MARK: The letter

    private func letter(isNarrow: Bool) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: size * 0.8) {
                recipient
                if composer.recipient == .person {
                    row(isNarrow: isNarrow, alignment: .top) {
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
                PaperNote(remark, font: font, size: size)
            }
            .disabled(composer.isSending)
            .inTextColumn(style)
            .padding(.top, 24)
            .padding(.bottom, size * 0.8)
            // In an overlay, so that typing doesn't lay out everything around it again.
            Color.clear
                .frame(minHeight: size * 10, maxHeight: .infinity)
                .overlay { LetterEditor(composer: composer, style: letterStyle, controller: controller) }
                .overlay(alignment: .top) { line }
                .overlay(alignment: .bottom) { line }
            VStack(alignment: .leading, spacing: size * 0.8) {
                if let failure = composer.saveFailure { PaperWarning("Not saved. \(failure)", size: size) }
                if let failure = composer.failure, !hasField(for: composer.failedField) { PaperWarning(failure, size: size) }
                Text("Once it’s sent, a letter can’t be changed or taken back.")
                    .fixedSize(horizontal: false, vertical: true)
                row(isNarrow: isNarrow) {
                    PaperButton(title: "Send", font: font, size: size) { composer.send() }
                        .focused($focus, equals: .mainButton)
                        .keyboardShortcut(.return)
                        .help("Send (⌘↩)")
                        .disabled(composer.isSending)
                    PaperButton(title: composer.isSending ? "Close" : "Don’t Send", font: font, size: size, isQuiet: true) {
                        composer.leave()
                    }
                    .focused($focus, equals: .closeButton)
                    if composer.isSending {
                        HStack(spacing: size * 0.8) {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                            PaperNote("Sending…", font: font, size: size)
                        }
                    }
                }
            }
            .inTextColumn(style)
            .padding(.vertical, size)
        }
    }

    /// What the letter is, and what becomes of its text otherwise.
    private var remark: String {
        let sender = "It arrives like this, from “\(account.account.signedInName ?? "")”. Your address isn’t in it."
        switch composer.source {
        case .note: return "This is a copy, and your note stays as it is. \(sender) If you change the text and don’t send it, it’s kept as a new note."
        case .waiting: return "\(sender) If you change the text and don’t send it, it’s kept as a note."
        case .reply, nil: return "\(sender) If you don’t send it, what you type stays as a note."
        }
    }

    private var line: some View { Color(nsColor: Palette.line).frame(height: 1).accessibilityHidden(true) }

    private var letterStyle: EditorStyle {
        var style = style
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

    private func message(
        _ title: String, _ text: String, isNarrow: Bool, @ViewBuilder buttons: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: size * 1.2) {
            Text(title)
                .font(Font(font.font(.bold, size: (size * 1.6).rounded())))
                .accessibilityAddTraits(.isHeader)
            Text(text).lineSpacing(size * 0.25).fixedSize(horizontal: false, vertical: true)
            row(isNarrow: isNarrow) { buttons() }
        }
        .inTextColumn(style)
        .padding(.vertical, 56)
    }

    private var done: some View {
        PaperButton(title: "Done", font: font, size: size) { composer.leave() }
            .focused($focus, equals: .mainButton)
    }

    private var showSent: some View {
        PaperButton(title: "Show Sent", font: font, size: size, isQuiet: true) {
            composer.showSent()
        }
    }

    // MARK: Focus

    private func startScreen() {
        // The fields are there only after this update.
        DispatchQueue.main.async {
            windowReader.turnOffSuggestions()
            windowReader.whenKey(focusStart)
        }
    }

    private func focusStart() {
        if composer.isSending {
            focus = .closeButton
        } else if composer.screen != .writing || !letters.hasAccount {
            focus = .mainButton
        } else if case .reply = composer.source {
            controller.focus()
        } else {
            // Not Send, where Return would send a letter that has only just opened.
            focus = .field(composer.recipient == .person ? .name : .recipient)
        }
    }

    /// Moves the focus because something came back from the server, which can take a while. Not
    /// if the user types in another window or in the sidebar by then.
    private func afterAnswer(_ moveFocus: @escaping () -> Void) {
        DispatchQueue.main.async {
            windowReader.whenKey {
                if !isTypingElsewhere { moveFocus() }
            }
        }
    }

    /// Whether the user types in a field of the sidebar. The search field doesn't count while
    /// it's empty, because SwiftUI itself puts the focus there when a focused button goes away.
    private var isTypingElsewhere: Bool {
        guard let editor = windowReader.window?.firstResponder as? NSTextView, editor.isFieldEditor, !editor.string.isEmpty,
              // One that is gone can still have the focus.
              let field = editor.delegate as? NSView, field.window != nil
        else { return false }
        return !windowReader.bounds.intersects(field.convert(field.bounds, to: windowReader))
    }

    private func announceScreen() {
        switch composer.screen {
        case .writing: return
        case .sending: AccessibilityNotification.Announcement("Sending…").post()
        case .sent: AccessibilityNotification.Announcement("Your letter is sent").post()
        case .waiting, .unknown: AccessibilityNotification.Announcement("Your letter isn’t sent yet").post()
        }
        afterAnswer(focusStart)
    }

    private func showFailure() {
        guard let failure = composer.failure else { return }
        AccessibilityNotification.Announcement(failure).post()
        afterAnswer {
            if composer.failedField == .text { return controller.focus() }
            focus = composer.failedField.flatMap { hasField(for: $0) ? .field($0) : nil } ?? .mainButton
        }
    }

    private func openAccount(_ screen: AccountFlow.Screen) {
        account.open(screen)
        openWindow(id: AccountWindow.id)
    }
}

/// The letter's text. A view of its own, so that typing updates nothing else.
private struct LetterEditor: View {
    let composer: LetterComposer
    let style: EditorStyle
    let controller: MarkdownEditorController

    var body: some View {
        MarkdownEditor(
            text: Binding(get: { composer.text }, set: { [generation = composer.generation] in
                composer.edit($0, generation: generation)
            }),
            style: style,
            controller: controller,
            hasTitle: true,
            isEditable: !composer.isSending
        )
        .id(composer.generation)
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

private extension View {
    /// As wide as the text of the letter, and above or below it.
    func inTextColumn(_ style: EditorStyle) -> some View {
        frame(maxWidth: style.textWidth, alignment: .leading)
            .padding(.horizontal, style.minimumHorizontalInset + 5)
            .frame(maxWidth: .infinity)
    }
}
