import AppKit
import RolltopEditor
import RolltopNotes
import SwiftUI

/// Asks for the password before it shows any notes. It never asks for the name or the
/// address, and shows only the name.
struct LockScreen: View {
    private enum Focus { case password, button }

    let name: String
    let account: AccountFlow
    let settings: AppearanceSettings
    @State private var password = ""
    @State private var failure: String?
    @State private var isWorking = false
    @FocusState private var focus: Focus?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: size) {
            Text(name)
                .font(Font(font.font(.bold, size: (size * 1.6).rounded())))
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
            field
            if let failure {
                Text(failure).accessibilityHidden(true)
                Text("If you’ve changed it on another Mac, use the old one here, or sign in with the new one.")
                    .font(Font(font.font(size: max(size - 2, 11))))
                    .foregroundStyle(Color(nsColor: Palette.secondaryText))
            }
            HStack(spacing: size * 0.8) {
                PaperButton(title: "Unlock", font: font, size: size, action: unlock)
                    .focused($focus, equals: .button)
                    .disabled(isWorking)
                if isWorking { ProgressView().controlSize(.small).accessibilityLabel("Unlocking…") }
            }
            HStack(spacing: size * 0.4) {
                link("Forgot password?", to: .resetPassword)
                if failure != nil { link("Sign in", to: .signIn) }
            }
            .padding(.leading, -size * 0.5)
        }
        .fixedSize(horizontal: false, vertical: true)
        .font(Font(font.font(size: size)))
        .foregroundStyle(Color(nsColor: Palette.text))
        .frame(width: size * 20)
        .padding(20)
        .frame(minWidth: 480, minHeight: 360)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: Palette.paper))
        .toolbarBackground(.hidden, for: .windowToolbar)
        .navigationTitle("Rolltop")
        // The field is there only after this update.
        .onAppear { DispatchQueue.main.async { focus = .password } }
    }

    private var font: EditorFont { settings.font }
    /// As in the account window.
    private var size: CGFloat { max(settings.textSize - 2, 12) }

    private var field: some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        return VStack(alignment: .leading, spacing: size * 0.35) {
            Text("Password").accessibilityHidden(true)
            SecureField("Password", text: $password, prompt: Text(""))
                .textFieldStyle(.plain)
                .textContentType(.password)
                .focused($focus, equals: .password)
                .onSubmit(unlock)
                .disabled(isWorking)
                .padding(.horizontal, size * 0.6)
                .padding(.vertical, size * 0.45)
                .background(Color(nsColor: Palette.panel), in: shape)
                .overlay {
                    shape.strokeBorder(
                        Color(nsColor: Palette.secondaryText).opacity(focus == .password ? 1 : 0.6),
                        lineWidth: focus == .password ? 2 : 1
                    )
                }
        }
    }

    private func link(_ title: String, to screen: AccountFlow.Screen) -> some View {
        PaperButton(title: title, font: font, size: size, isQuiet: true) {
            account.open(screen)
            openWindow(id: AccountWindow.id)
        }
        .disabled(isWorking)
    }

    private func unlock() {
        guard !isWorking, !password.isEmpty else { return }
        isWorking = true
        Task {
            failure = await account.unlock(password: password)
            password = ""
            isWorking = false
            if let failure { AccessibilityNotification.Announcement(failure).post() }
            // The field works again only after this update.
            DispatchQueue.main.async { focus = .password }
        }
    }
}

extension View {
    /// Closes the window when the notes are locked. Every window that shows something of the
    /// user's needs this, apart from the main one, which shows the lock screen then.
    func closesWhenLocked(_ app: AppModel) -> some View { modifier(ClosesWhenLocked(app: app)) }
}

private struct ClosesWhenLocked: ViewModifier {
    let app: AppModel
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content.onChange(of: app.lockCount) { dismiss() }
    }
}

/// Decides whether macOS may save the window's state, to open it like that again. It might
/// save text that is in the window, so not while the lock is on.
struct WindowRestoration: NSViewRepresentable {
    let isAllowed: Bool

    func makeNSView(context: Context) -> RestorationView { RestorationView() }
    func updateNSView(_ view: RestorationView, context: Context) { view.isAllowed = isAllowed }

    final class RestorationView: NSView {
        var isAllowed = true { didSet { apply() } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        private func apply() { window?.isRestorable = isAllowed }
    }
}
