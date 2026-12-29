import RolltopEditor
import RolltopNotes
import SwiftUI

/// The Settings window: font, text size, theme, account and export. Changes apply at once.
struct SettingsView: View {
    @Bindable var settings: AppearanceSettings
    let account: AccountFlow
    let export: ExportModel

    var body: some View {
        Form {
            Picker("Font", selection: $settings.font) {
                ForEach(EditorFont.allCases) { font in
                    Text(font.name)
                        .font(Font(font.font(size: 15)))
                        .tag(font)
                }
            }
            .pickerStyle(.radioGroup)
            .padding(.bottom, 12)

            LabeledContent("Text size") {
                HStack {
                    Slider(value: $settings.textSize, in: AppearanceSettings.textSizes)
                        .labelsHidden()
                        .accessibilityLabel("Text size")
                        .accessibilityValue("\(Int(settings.textSize)) points")
                    Text("\(Int(settings.textSize)) pt")
                        .monospacedDigit()
                        .frame(width: 40, alignment: .trailing)
                        .accessibilityHidden(true)
                }
            }
            .padding(.bottom, 12)

            Picker("Theme", selection: $settings.theme) {
                Text("System").tag(Theme.system)
                Text("Light").tag(Theme.light)
                Text("Dark").tag(Theme.dark)
            }
            .pickerStyle(.segmented)

            Divider().padding(.vertical, 12)

            LabeledContent("Account") { AccountSettings(flow: account) }

            // Not while the notes can't be opened: then it may not be known.
            if account.account.signedInName != nil || account.account.isLockOn || account.account.isLockOff {
                LabeledContent("Lock") { LockSettings(flow: account) }
                    .padding(.top, 12)
            }

            Divider().padding(.vertical, 12)

            LabeledContent("Export") { ExportSettings(model: export) }
        }
        .padding(24)
        .frame(width: 420)
        .fixedSize()
        .containerBackground(Color(nsColor: Palette.paper), for: .window)
        .toolbarBackground(.hidden, for: .windowToolbar)
    }
}

/// Who is signed in, and the ways into the account window.
private struct AccountSettings: View {
    let flow: AccountFlow
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let name = flow.account.lockedName {
                Text("The notes of “\(name)” are locked. Unlock them to see and change the account.")
                    .foregroundStyle(Color(nsColor: Palette.secondaryText))
            } else if let name = flow.account.signedInName {
                Text("Signed in as “\(name)”")
                    .lineLimit(2)
                HStack {
                    Button("Change Password…") { open(.changePassword) }
                    Button("Sign Out…") { open(.signOut) }
                }
            } else if let failure = flow.restoreFailure {
                Text(failure)
                    .textSelection(.enabled)
                Button("Try Again") { flow.restore() }
            } else {
                Text("You don’t need an account to write notes. But without one, the only key to your notes is in this Mac’s Keychain. If you lose that, you lose your notes.")
                    .foregroundStyle(Color(nsColor: Palette.secondaryText))
                HStack {
                    Button("Sign Up…") { open(.signUp) }
                    Button("Sign In…") { open(.signIn) }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func open(_ screen: AccountFlow.Screen) {
        flow.open(screen)
        openWindow(id: AccountWindow.id)
    }
}

/// Whether Rolltop asks for the password when it opens.
private struct LockSettings: View {
    let flow: AccountFlow
    @State private var touchIDFailure: String?
    @Environment(\.openWindow) private var openWindow

    private var state: String {
        if flow.account.isLockOn { return "Rolltop asks for your account’s password when it opens." }
        if flow.account.signedInName != nil { return "Rolltop can ask for your account’s password when it opens." }
        return "The lock is off. To turn it on, sign in first."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(state)
                .foregroundStyle(Color(nsColor: Palette.secondaryText))
            // Without an account there is no password to lock with.
            if flow.account.lockedName == nil, flow.account.isLockOn || flow.account.signedInName != nil {
                Button(flow.account.isLockOn ? "Turn Off Lock…" : "Turn On Lock…") {
                    flow.open(flow.account.isLockOn ? .turnOffLock : .turnOnLock)
                    openWindow(id: AccountWindow.id)
                }
                touchID
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .refreshesTouchID(flow.account)
    }

    /// Only while the lock is on and this Mac has Touch ID. The lid may be closed now, though.
    @ViewBuilder private var touchID: some View {
        if flow.account.isTouchIDOn {
            Text("Touch ID unlocks your notes too.")
                .foregroundStyle(Color(nsColor: Palette.secondaryText))
            Button("Turn Off Touch ID") {
                Task {
                    do throws(TouchIDFailure) {
                        try await flow.account.turnOffTouchID()
                        touchIDFailure = nil
                    } catch {
                        touchIDFailure = error.message
                    }
                }
            }
            if let touchIDFailure { Text(touchIDFailure).textSelection(.enabled) }
        } else {
            if let notice = flow.account.touchIDNotice {
                Text(notice).foregroundStyle(Color(nsColor: Palette.secondaryText))
            }
            if flow.account.canTurnOnTouchID {
                Button("Turn On Touch ID…") {
                    touchIDFailure = nil
                    flow.open(.turnOnTouchID)
                    openWindow(id: AccountWindow.id)
                }
            }
        }
    }
}
