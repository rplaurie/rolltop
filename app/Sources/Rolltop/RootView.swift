import AppKit
import RolltopEditor
import RolltopNotes
import SwiftUI

/// The notes, or why they can't be shown.
struct RootView: View {
    let app: AppModel
    let settings: AppearanceSettings
    let focusMode: FocusMode
    let syncStatus: SyncStatusView
    let account: AccountFlow
    let letters: LetterParts
    var printer: Printer?

    var body: some View {
        content
            .background(WindowRestoration(isAllowed: !app.isLockOn))
            .overlay(alignment: .bottom) { if let printer { PrintProgress(printer: printer) } }
    }

    @ViewBuilder private var content: some View {
        switch app.state {
        case .opening:
            Color(nsColor: Palette.paper)
        case .ready(let notes):
            MainWindow(model: notes, settings: settings, focusMode: focusMode, syncStatus: syncStatus, letters: letters)
        case .failed(let error):
            VaultErrorView(error: error, vaultURL: app.opener.vaultURL, isWaiting: account.isKeychainSlow) {
                Task { await account.openNotes() }
            }
        case .locked(let name):
            LockScreen(name: name, account: account, settings: settings)
        }
    }
}

struct VaultErrorView: View {
    let error: VaultOpenError
    let vaultURL: URL
    /// Whether trying again takes longer than a moment.
    var isWaiting = false
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(error.title, systemImage: "lock.trianglebadge.exclamationmark")
        } description: {
            Text(error.message)
                .textSelection(.enabled)
                .frame(maxWidth: 420)
        } actions: {
            Button("Try Again", action: retry)
                .keyboardShortcut(.defaultAction)
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([vaultURL])
            }
            if isWaiting { KeychainProgress() }
        }
        .frame(minWidth: 480, minHeight: 360)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: Palette.paper))
    }
}

/// Shows that Rolltop waits for the Keychain, which may be waiting for the user.
struct KeychainProgress: View {
    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text("Waiting for your Keychain…")
        }
        .foregroundStyle(Color(nsColor: Palette.secondaryText))
    }
}
