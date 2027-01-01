import AppKit
import RolltopEditor
import RolltopNotes
import SwiftUI

/// Signing up, signing in and the other things to do with an account. Everything in it
/// grows with the text size of the notes.
struct AccountWindow: View {
    static let id = "account"
    private static let failureID = "failure"

    private enum Focus: Hashable {
        case field(AccountFlow.Field)
        case mainButton
    }

    @Bindable var flow: AccountFlow
    let settings: AppearanceSettings
    /// Asks before something unfinished is lost. Returns whether to stop.
    var ask: (AccountFlow.Question) -> Bool = { askToStop($0, button: "Stop") }
    let close: () -> Void
    @FocusState private var focus: Focus?
    @State private var contentHeight: CGFloat = 400
    @State private var hasCopied = false
    @State private var windowReader = WindowReader.ReaderView()

    var body: some View {
        ScrollViewReader { proxy in
            scrollingContent
                .onChange(of: flow.failureCount) { showFailure(in: proxy) }
        }
        .frame(width: width, height: min(contentHeight, maximumHeight))
        .font(Font(font.font(size: size)))
        .foregroundStyle(Color(nsColor: Palette.text))
        .onSubmit { flow.submit() }
        .background(WindowCloseGuard(mayClose: stop))
        .background(WindowReader(view: windowReader, onOpen: startScreen))
        .containerBackground(Color(nsColor: Palette.paper), for: .window)
        .toolbarBackground(.hidden, for: .windowToolbar)
        .onChange(of: flow.screen) {
            hasCopied = false
            startScreen()
        }
        .onChange(of: flow.isWorking) {
            if flow.isWorking { AccessibilityNotification.Announcement(progress).post() }
        }
    }

    /// Puts the focus where a new screen starts.
    private func startScreen() {
        // Its fields are there only after this update.
        DispatchQueue.main.async {
            windowReader.turnOffSuggestions()
            moveFocus(to: firstFocus)
        }
    }

    /// Waits until the window is in front. Moving the focus in a window behind another,
    /// for example when a slow server answers, takes it from the text field in front.
    private func moveFocus(to place: Focus) {
        windowReader.whenKey { focus = place }
    }

    private var scrollingContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: size * 1.2) {
                // A new screen gets new fields, so the focus and VoiceOver start over.
                screen.id(flow.screen)
            }
            .padding(.horizontal, size * 2.4)
            .padding(.top, 20)
            .padding(.bottom, size * 2.2)
            .frame(width: width, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func showFailure(in proxy: ScrollViewProxy) {
        guard let failure = flow.failure else { return }
        AccessibilityNotification.Announcement(failure).post()
        // The message is there only after this update, and the fields work again.
        DispatchQueue.main.async {
            moveFocus(to: flow.failedField.map(Focus.field) ?? .mainButton)
            proxy.scrollTo(Self.failureID)
        }
    }

    // MARK: Sizes

    private var font: EditorFont { settings.font }
    private var size: CGFloat { settings.formTextSize }
    private var width: CGFloat { min(size * 31, (NSScreen.main?.visibleFrame.width ?? 1200) - 80) }
    private var maximumHeight: CGFloat { (NSScreen.main?.visibleFrame.height ?? 800) - 60 }

    // MARK: Screens

    @ViewBuilder private var screen: some View {
        switch flow.screen {
        case .signUp: signUp
        case .recoveryKey: recoveryKey
        case .confirmation: confirmation
        case .signIn: signIn
        case .resetPassword: resetPassword
        case .otherNotes: otherNotes
        case .changePassword: changePassword
        case .signOut:
            title("Sign out?")
            text("Your notes stay on this Mac, and you can go on writing. To sign in again, you need your name, address and password.")
            if flow.account.isLockOn { text("Signing out also turns off the lock. From then on, the notes on this Mac open without a password.") }
            if flow.letters?.isTurnedOn == true { lettersAfterSigningOut }
            footer("Sign Out")
        case .turnOnLock:
            title("Lock Rolltop with your password?")
            text("Each time Rolltop opens, it asks for your account’s password. You don’t need to be online for that. Until you type it, the notes on this Mac can’t be read, not even with a copy of its files.")
            text("If you forget the password, only your recovery key opens the notes. Copies of this Mac from before now, such as backups, aren’t locked. A password that is easy to guess doesn’t protect much.")
            currentPasswordField("Password")
            footer("Turn On Lock")
        case .turnOffLock:
            title("Turn off the lock?")
            text("Rolltop then opens without a password. The key to your notes goes back to this Mac’s Keychain.")
            currentPasswordField("Password")
            footer("Turn Off Lock")
        case .turnOnTouchID:
            title("Unlock with Touch ID?")
            text("The lock screen then takes a fingerprint too. Your password always works as well.")
            text("Anyone whose fingerprint is on this Mac can then open your notes. If the fingerprints or the lock’s password change, Touch ID turns itself off.")
            currentPasswordField("Password")
            footer("Turn On Touch ID")
        case .done(let outcome): done(outcome)
        case nil: EmptyView()
        }
    }

    @ViewBuilder private var signUp: some View {
        title("Sign up")
        text("You don’t need an account to write notes. With one, you can get back the key to your notes if this Mac’s Keychain is lost.")
        if flow.account.hasNotesOfAnotherAccount {
            warning("The notes on this Mac were last used with another account. If you sign up, all of them join the new account. If you don’t want that, cancel now.")
        }
        nameField
        addressField(hint: "At least 12 characters without the spaces, such as 123 Shady Lane. You type it by hand each time you sign in. Whoever you write a letter to sees it.")
        newPasswordFields("Password")
        footer("Continue")
        link("I already have an account", to: .signIn)
    }

    @ViewBuilder private var recoveryKey: some View {
        title("Save your recovery key")
        text("If you forget your password, these 24 words are the only way back into your account. Write them down or print them. Nobody can show them to you again.")
        RecoveryKeyWords(words: flow.recoveryWords, font: font, size: size)
        HStack(spacing: size * 0.4) {
            quietButton(hasCopied ? "Copied" : "Copy") {
                RecoveryKeyOutput.copy(flow.recoveryWords, to: .general)
                hasCopied = true
                AccessibilityNotification.Announcement("Copied").post()
            }
            quietButton("Print…") {
                RecoveryKeyOutput.print(flow.recoveryWords, over: NSApp.keyWindow)
            }
        }
        .padding(.leading, -size * 0.5)
        note("Your account doesn’t exist yet. It’s created after the next step.")
        footer("I’ve Saved Them")
    }

    @ViewBuilder private var confirmation: some View {
        title("Check your recovery key")
        text("Type these words from what you saved. Then your account is created.")
        ForEach(Array(flow.wordPositions.enumerated()), id: \.offset) { index, position in
            field("Word \(position)", .word(index), text: Binding(
                get: { flow.words.indices.contains(index) ? flow.words[index] : "" },
                set: { if flow.words.indices.contains(index) { flow.words[index] = $0 } }
            ))
            .autocorrectionDisabled()
        }
        footer(flow.failedField == nil && flow.failure != nil ? "Try Again" : "Create Account")
        quietButton("Show the recovery key again") { flow.showRecoveryKeyAgain() }
            .disabled(flow.isWorking)
            .padding(.leading, -size * 0.5)
    }

    @ViewBuilder private var signIn: some View {
        title("Sign in")
        text(flow.account.lockedName == nil
            ? "The notes on this Mac stay here, and become part of the account."
            : "This unlocks the notes on this Mac, if they are in this account. From then on, they unlock with this password.")
        nameField
        addressField(hint: nil)
        currentPasswordField("Password")
        footer("Sign In")
        HStack(spacing: size * 0.4) {
            link("Forgot password?", to: .resetPassword)
            if flow.account.lockedName == nil { link("I don’t have an account", to: .signUp) }
        }
    }

    @ViewBuilder private var resetPassword: some View {
        title("Forgot your password?")
        text("Set a new one with your recovery key. This signs you in here and signs out your other Macs. The recovery key keeps working.")
        nameField
        addressField(hint: nil)
        labelled("Recovery key", .recoveryKey, hint: "All 24 words, in order.") {
            TextField("Recovery key", text: $flow.recoveryKey, prompt: Text(""), axis: .vertical)
                .lineLimit(4...8)
                .autocorrectionDisabled()
        }
        newPasswordFields("New password")
        footer("Set Password")
        link("Back to signing in", to: .signIn)
    }

    @ViewBuilder private var otherNotes: some View {
        title("Add the notes on this Mac?")
        if flow.outcomeOfJoining == .passwordReset { text("Your new password is set.") }
        text("The notes on this Mac were last used with another account. If you go on, all of them join the account of “\(flow.account.waitingName ?? "")”.")
        text("If you don’t want that, cancel. The notes then stay as they are, and you aren’t signed in.")
        footer("Add Notes and Sign In")
    }

    @ViewBuilder private var changePassword: some View {
        title("Change password")
        text("This signs out your other Macs. Your recovery key keeps working.")
        currentPasswordField("Current password")
        newPasswordFields("New password")
        footer("Change Password")
    }

    @ViewBuilder private var lettersAfterSigningOut: some View {
        VStack(alignment: .leading, spacing: size * 0.35) {
            Toggle("Turn off letters on this Mac", isOn: $flow.turnsOffLetters)
                .toggleStyle(.checkbox)
                .disabled(flow.isWorking)
            note("Do this if you won’t sign in here again. Otherwise, new letters wait for this Mac for up to 90 days.")
        }
        if flow.turnsOffLetters { currentPasswordField("Password") }
    }

    @ViewBuilder private func done(_ outcome: AccountFlow.Outcome) -> some View {
        let name = flow.account.signedInName ?? ""
        switch outcome {
        case .signedUp:
            title("Your account is ready")
            text("You’re signed in as “\(name)”. Keep your recovery key somewhere safe.")
        case .signedIn:
            title("You’re signed in")
            text("Welcome back, “\(name)”.")
        case .passwordReset:
            title("Your new password is set")
            text("You’re signed in as “\(name)”. Your recovery key still works.")
        case .passwordChanged:
            title("Your password is changed")
            text("You’re still signed in here. On your other Macs, sign in with the new password.")
        case .signedOut:
            title("You’re signed out")
            text("Your notes are still on this Mac.")
        case .lockOn:
            title("The lock is on")
            text("Rolltop asks for your password the next time it opens. To lock it sooner, choose Lock Now from the Rolltop menu.")
        case .lockOff:
            title("The lock is off")
            text("Rolltop opens without a password.")
        case .touchIDOn:
            title("Touch ID is on")
            text("The next time your notes are locked, you can unlock them with a fingerprint.")
        }
        if flow.hasTurnedOffTouchID {
            text("The lock has changed with this, so Touch ID no longer opens it. You can turn it on again in Settings.")
        }
        failure
        PaperButton(title: "Done", font: font, size: size, action: leave)
            .focused($focus, equals: .mainButton)
            .keyboardShortcut(.cancelAction)
    }

    // MARK: Fields

    private var firstFocus: Focus {
        switch flow.screen {
        case .signUp, .signIn, .resetPassword: .field(.name)
        case .changePassword, .turnOnLock, .turnOffLock, .turnOnTouchID: .field(.password)
        case .confirmation: .field(.word(0))
        default: .mainButton
        }
    }

    private var nameField: some View {
        field("Name", .name, text: $flow.name)
            .textContentType(.username)
            .autocorrectionDisabled()
    }

    /// Has no content type, so nothing offers to fill it in, and nothing remembers it.
    private func addressField(hint: String?) -> some View {
        field("Address", .address, text: $flow.address, hint: hint)
            .textContentType(nil)
            .autocorrectionDisabled()
    }

    private func currentPasswordField(_ label: String) -> some View {
        labelled(label, .password) {
            SecureField(label, text: $flow.password, prompt: Text(""))
                .textContentType(.password)
        }
    }

    @ViewBuilder private func newPasswordFields(_ label: String) -> some View {
        labelled(label, .newPassword, hint: "At least \(AccountFlow.newPasswordMinimum) characters. A password manager can make one and remember it.") {
            SecureField(label, text: $flow.newPassword, prompt: Text(""))
                .textContentType(.newPassword)
        }
        labelled("Repeat password", .repeatedPassword) {
            SecureField("Repeat password", text: $flow.repeatedPassword, prompt: Text(""))
                .textContentType(.newPassword)
        }
    }

    private func field(_ label: String, _ field: AccountFlow.Field, text: Binding<String>, hint: String? = nil) -> some View {
        labelled(label, field, hint: hint) { TextField(label, text: text, prompt: Text("")) }
    }

    /// A field with its label above it, and a hint and what is wrong with it below.
    private func labelled(
        _ label: String, _ id: AccountFlow.Field, hint: String? = nil, @ViewBuilder field: () -> some View
    ) -> some View {
        let field = field()
        return PaperField(label: label, hint: hint, isFocused: focus == .field(id), font: font, size: size) {
            field
                .focused($focus, equals: .field(id))
                .disabled(flow.isWorking)
        } failure: {
            if flow.failedField == id { failure }
        }
    }

    // MARK: Text and buttons

    private func title(_ title: String) -> some View {
        Text(title)
            .font(Font(font.font(.bold, size: (size * 1.6).rounded())))
            .accessibilityAddTraits(.isHeader)
    }

    private func text(_ text: String) -> some View {
        Text(text).lineSpacing(size * 0.25).fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ text: String) -> some View {
        PaperNote(text, font: font, size: size)
    }

    private func warning(_ message: String) -> some View {
        PaperWarning(message, size: size)
    }

    @ViewBuilder private var failure: some View {
        if let failure = flow.failure { warning(failure).id(Self.failureID) }
    }

    private func quietButton(_ title: String, action: @escaping () -> Void) -> some View {
        PaperButton(title: title, font: font, size: size, isQuiet: true, action: action)
    }

    private func link(_ title: String, to screen: AccountFlow.Screen) -> some View {
        quietButton(title) { flow.change(to: screen) }
            .disabled(flow.isWorking)
            .padding(.leading, -size * 0.5)
    }

    /// What went wrong, unless a field shows it, then the main button and Cancel.
    @ViewBuilder private func footer(_ title: String) -> some View {
        if flow.failedField == nil { failure }
        HStack(spacing: size * 0.8) {
            PaperButton(title: title, font: font, size: size) { flow.submit() }
                .focused($focus, equals: .mainButton)
                .disabled(flow.isWorking)
            quietButton("Cancel", action: leave)
                .keyboardShortcut(.cancelAction)
                .disabled(!flow.canStop)
            if flow.isWorking {
                ProgressView().controlSize(.small).accessibilityLabel(progress)
                note(progress).accessibilityHidden(true)
            }
        }
    }

    private var progress: String {
        switch flow.screen {
        case .signUp: "Checking…"
        case .confirmation: "Creating account…"
        case .signOut: "Signing out…"
        case .changePassword, .resetPassword: "Setting password…"
        case .turnOnLock, .turnOffLock, .turnOnTouchID: "Checking password…"
        default: "Signing in…"
        }
    }

    // MARK: Closing

    private func leave() {
        if stop() { close() }
    }

    /// Forgets everything if the window may close. Returns whether it may.
    private func stop() -> Bool {
        guard flow.canStop else { return false }
        if let question = flow.stopQuestion, !ask(question) { return false }
        flow.stop()
        return true
    }
}

/// Reaches the window for what SwiftUI can't do in it.
struct WindowReader: NSViewRepresentable {
    let view: ReaderView
    /// Called when the window is there, and when it opens again without a keyboard focus.
    /// Before that, no field can get it.
    let onOpen: () -> Void

    func makeNSView(context: Context) -> ReaderView { view }
    func updateNSView(_ view: ReaderView, context: Context) { view.onOpen = onOpen }

    final class ReaderView: NSView {
        var onOpen: () -> Void = {}
        /// What `whenKey` still has to do.
        private var waiting: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowBecameKey), name: NSWindow.didBecomeKeyNotification, object: window
            )
            // Not in the middle of an update.
            DispatchQueue.main.async { self.onOpen() }
        }

        @objc private func windowBecameKey() {
            if waiting != nil {
                // SwiftUI hears that the window is key at the same time as this.
                DispatchQueue.main.async {
                    if let waiting = self.waiting { self.whenKey(waiting) }
                }
            } else if let window, window.firstResponder === window {
                onOpen()
            }
        }

        /// Does `action` now if this is the key window, or when it next is. Only the
        /// last action waits.
        func whenKey(_ action: @escaping () -> Void) {
            if window?.isKeyWindow == true {
                waiting = nil
                action()
            } else {
                waiting = action
            }
        }

        /// Turns off macOS's suggestions in all text fields, so that it can't learn or
        /// offer an address.
        func turnOffSuggestions() {
            func turnOff(in view: NSView) {
                (view as? NSTextField)?.isAutomaticTextCompletionEnabled = false
                view.subviews.forEach(turnOff)
            }
            if let content = window?.contentView { turnOff(in: content) }
        }
    }
}

/// Asks whether to leave a sign-up unfinished.
@MainActor
func askToStop(_ question: AccountFlow.Question, button: String) -> Bool {
    let alert = NSAlert()
    alert.messageText = question.title
    alert.informativeText = question.message
    alert.addButton(withTitle: "Keep Going")
    alert.addButton(withTitle: button)
    return alert.runModal() == .alertSecondButtonReturn
}
