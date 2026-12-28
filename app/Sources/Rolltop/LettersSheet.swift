import RolltopCore
import RolltopEditor
import RolltopNotes
import SwiftUI

/// What the main window asks about letters: the password to turn them on, whether to trust
/// someone's new key, and which Macs get them.
struct LettersSheet: View {
    let sheet: LettersModel.Sheet
    let letters: LettersModel
    let settings: AppearanceSettings
    let close: () -> Void

    @State private var password = ""
    @State private var hasAsked = false
    /// The Mac to take off the list, once the user has chosen one.
    @State private var doomed: MacWithLetters?
    @State private var isWorking = false
    @State private var failure: String?
    @FocusState private var isPasswordFocused: Bool

    private var font: EditorFont { settings.font }
    private var size: CGFloat { settings.formTextSize }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: size) {
                switch sheet {
                case .turnOn: turnOn
                case .keyChange(let change): keyChange(change)
                case .macs: if let doomed { remove(doomed) } else { macs }
                }
            }
            .padding(size * 2)
            .frame(width: min(size * 30, 800), alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: (NSScreen.main?.visibleFrame.height ?? 800) - 160)
        .fixedSize(horizontal: true, vertical: true)
        .font(Font(font.font(size: size)))
        .foregroundStyle(Color(nsColor: Palette.text))
        .background(Color(nsColor: Palette.paper))
        .interactiveDismissDisabled(isWorking)
    }

    @ViewBuilder private var turnOn: some View {
        title("Turn on letters on this Mac")
        text("Your password proves that this Mac is yours. From then on, it gets your letters too.")
        let work = { () async throws(LettersError) in try await letters.turnOn(password: password) }
        passwordField(work)
        footer("Turn On", isEnabled: !password.isEmpty, work)
    }

    @ViewBuilder private func keyChange(_ change: KeyChange) -> some View {
        let name = change.name().isEmpty ? "This person" : "“\(change.name())”"
        title("\(name) has a new key")
        text("A key makes sure that only the right person can read your letters, and that their letters are really from them. It changes if someone sets up their letters from scratch. But it would also change if someone else were posing as them.")
        text("Ask them some other way, such as by phone or in person, whether they set up their letters again. Until you accept the new key, nothing is sent to them, and letters from them aren’t shown.")
        Toggle("I’ve asked them, and the new key is theirs", isOn: $hasAsked)
            .toggleStyle(.checkbox)
        footer("Accept New Key", cancel: "Not Now", isEnabled: hasAsked) { () async throws(LettersError) in try letters.accept(change) }
    }

    @ViewBuilder private var macs: some View {
        title("Macs with letters")
        text(letters.macs.isEmpty ? "Letters are off on this Mac, so it doesn’t know which others have them." : "These Macs get your letters. Remove one that you’ve lost or don’t use any more. If you don’t know one, remove it, then change your password.")
        ForEach(letters.macs, id: \.number) { mac in
            HStack {
                Text(mac.isThisMac ? "Mac \(mac.number), this one" : "Mac \(mac.number)")
                Spacer()
                PaperButton(title: "Remove…", font: font, size: size, isQuiet: true) {
                    failure = nil
                    doomed = mac
                }
                .accessibilityLabel("Remove Mac \(mac.number)")
            }
        }
        if !letters.macs.isEmpty {
            PaperNote("Macs are numbered in the order in which they got letters.", font: font, size: size)
        }
        PaperButton(title: "Done", font: font, size: size, action: close)
            .keyboardShortcut(.cancelAction)
    }

    @ViewBuilder private func remove(_ mac: MacWithLetters) -> some View {
        title(mac.isThisMac ? "Turn off letters on this Mac?" : "Remove Mac \(mac.number)?")
        text(mac.isThisMac
            ? "It gets no more letters. You stay signed in, and your letters and notes stay here."
            : "It gets no more letters, and is signed out. Letters that it already has stay there.")
        let work = { () async throws(LettersError) in try await letters.removeMac(mac.number, password: password) }
        passwordField(work)
        footer(mac.isThisMac ? "Turn Off" : "Remove", isEnabled: !password.isEmpty, work)
    }

    // MARK: Parts

    private func title(_ title: String) -> some View {
        Text(title)
            .font(Font(font.font(.bold, size: (size * 1.4).rounded())))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    private func text(_ text: String) -> some View {
        Text(text).lineSpacing(size * 0.25).fixedSize(horizontal: false, vertical: true)
    }

    private func passwordField(_ work: @escaping () async throws(LettersError) -> Void) -> some View {
        PaperField(label: "Password", isFocused: isPasswordFocused, font: font, size: size) {
            SecureField("Password", text: $password, prompt: Text(""))
                .textContentType(.password)
                .focused($isPasswordFocused)
                .disabled(isWorking)
                .onSubmit { if !password.isEmpty { run(work) } }
                .onAppear { DispatchQueue.main.async { isPasswordFocused = true } }
        } failure: {}
    }

    @ViewBuilder private func footer(
        _ title: String, cancel: String = "Cancel", isEnabled: Bool, _ work: @escaping () async throws(LettersError) -> Void
    ) -> some View {
        if let failure { PaperWarning(failure, size: size) }
        HStack(spacing: size * 0.8) {
            PaperButton(title: title, font: font, size: size) { run(work) }
                .disabled(isWorking || !isEnabled)
            PaperButton(title: cancel, font: font, size: size, isQuiet: true, action: close)
                .keyboardShortcut(.cancelAction)
                .disabled(isWorking)
            if isWorking { ProgressView().controlSize(.small).accessibilityLabel("Working…") }
        }
    }

    private func run(_ work: @escaping () async throws(LettersError) -> Void) {
        guard !isWorking else { return }
        isWorking = true
        failure = nil
        Task {
            do throws(LettersError) {
                try await work()
                isWorking = false
                close()
            } catch {
                isWorking = false
                failure = error == .NotFound ? "The key has changed again meanwhile. Close this and look at the new one." : error.message
                AccessibilityNotification.Announcement(failure ?? "").post()
            }
        }
    }
}
