import RolltopEditor
import RolltopNotes
import SwiftUI

/// The Settings window. Changes apply at once. The window is as high as the open tab.
struct SettingsView: View {
    let settings: AppearanceSettings
    let account: AccountFlow
    let export: ExportModel

    var body: some View {
        TabView {
            Tab("Formatting", systemImage: "textformat") {
                FormattingSettings(settings: settings).settingsTab()
            }
            Tab("Account", systemImage: "person.crop.circle") {
                AccountTab(account: account, export: export).settingsTab()
            }
        }
    }
}

extension View {
    /// The margins, width and background of a tab in Settings.
    func settingsTab() -> some View {
        padding(24)
            .frame(width: 460)
            .fixedSize()
            .containerBackground(Color(nsColor: Palette.paper), for: .window)
            .toolbarBackground(.hidden, for: .windowToolbar)
    }
}

/// How notes and letters look.
struct FormattingSettings: View {
    @Bindable var settings: AppearanceSettings

    var body: some View {
        Form {
            Picker("Theme", selection: $settings.theme) {
                Text("System").tag(Theme.system)
                Text("Light").tag(Theme.light)
                Text("Dark").tag(Theme.dark)
            }
            .pickerStyle(.segmented)
            .padding(.bottom, 12)

            LabeledContent("Font") { FontPicker(selection: $settings.font) }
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

            Picker("Paragraph spacing", selection: $settings.paragraphSpacing) {
                ForEach(ParagraphSpacing.allCases) { Text($0.name).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.bottom, 12)

            Toggle("Check spelling while typing", isOn: $settings.checksSpelling)
        }
        // So that the list of fonts opens at once. The window doesn't wait for it.
        .task(priority: .utility) {
            await Task.detached { EditorFont.preload(size: FontPicker.textSize) }.value
        }
    }
}

/// The account with what it has used, the lock and the export.
struct AccountTab: View {
    let account: AccountFlow
    let export: ExportModel

    var body: some View {
        Form {
            LabeledContent("Account") { AccountSettings(flow: account) }
            UsageSettings(model: account.usage)

            // Not while the notes can't be opened: then it may not be known.
            if account.account.signedInName != nil || account.account.isLockOn || account.account.isLockOff {
                Divider().padding(.vertical, 12)
                LabeledContent("Lock") { LockSettings(flow: account) }
            }

            Divider().padding(.vertical, 12)

            LabeledContent("Export") { ExportSettings(model: export) }
        }
        .asksForUsage(account.usage)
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
            } else if let name = flow.account.signedInName, let address = flow.account.signedInAddress {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Signed in as “\(name)”")
                        .lineLimit(2)
                    // All of it: the core keeps at most eight lines and 256 letters.
                    Text(verbatim: address)
                        .foregroundStyle(Color(nsColor: Palette.secondaryText))
                        .accessibilityLabel("Your address: \(address)")
                }
                HStack {
                    Button("Change Password…") { open(.changePassword) }
                    Button("Sign Out…") { open(.signOut) }
                }
            } else if flow.isKeychainSlow {
                KeychainProgress()
            } else if let failure = flow.restoreFailure {
                Text(failure)
                    .textSelection(.enabled)
                Button("Try Again") { Task { await flow.restore() } }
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
