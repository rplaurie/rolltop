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
            VaultErrorView(error: error, vaultURL: app.opener.vaultURL, retry: retry)
        case .locked(let name):
            LockScreen(name: name, account: account, settings: settings)
        }
    }

    private func retry() {
        Task {
            await app.openInBackground()
            // It may be sealed with the key that couldn't be read before.
            if account.account.signedInName == nil { account.restore() }
        }
    }
}

struct VaultErrorView: View {
    let error: VaultOpenError
    let vaultURL: URL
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
        }
        .frame(minWidth: 480, minHeight: 360)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: Palette.paper))
    }
}
