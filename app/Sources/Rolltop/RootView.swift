import AppKit
import RolltopEditor
import RolltopNotes
import SwiftUI

/// The first window: the notes, or why they can't be shown.
struct RootView: View {
    static let sceneID = "main"

    let app: AppModel
    let settings: AppearanceSettings
    let syncStatus: SyncStatusView
    let account: AccountFlow
    let letters: LetterParts
    var printer: Printer?
    /// Whether it is closed while others are open. SwiftUI keeps it then, and shows it again as it
    /// was, so there must be no notes in it: they could be locked by then.
    @State private var isClosed = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ZStack { if isClosed { Color(nsColor: Palette.paper) } else { content } }
            .background(WindowLink(notes: app.notes) { isClosed = false } didClose: {
                app.windowDidClose($0)
                isClosed = true
            })
            .background(WindowRestoration(isAllowed: !app.isLockOn))
            .overlay(alignment: .bottom) { if let printer { PrintProgress(printer: printer, window: app.notes?.id) } }
    }

    @ViewBuilder private var content: some View {
        switch app.state {
        case .opening:
            Color(nsColor: Palette.paper)
        case .ready(let notes):
            MainWindow(
                model: notes, settings: settings, focusMode: notes.focusMode, syncStatus: syncStatus, letters: letters,
                openInNewWindow: { openNote($0, from: notes, in: app, openWindow) }
            )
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
