import AppKit
import RolltopNotes
import SwiftUI

/// The notes, or why they can't be shown.
struct RootView: View {
    let app: AppModel

    var body: some View {
        switch app.state {
        case .opening:
            Color(nsColor: .textBackgroundColor)
        case .ready(let notes):
            MainWindow(model: notes)
        case .failed(let error):
            VaultErrorView(error: error, vaultURL: app.opener.vaultURL, retry: app.open)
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
    }
}
