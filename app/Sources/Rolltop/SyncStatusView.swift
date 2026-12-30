import RolltopCore
import RolltopEditor
import RolltopNotes
import SwiftUI

/// How syncing is going, as an icon for `SidebarFooter`. Its tooltip says it in a few words, and
/// a click shows more. Without an account there is nothing. While the Keychain takes a while to
/// say whether there is one, a line says that.
struct SyncStatusView: View {
    let sync: SyncModel
    let account: AccountFlow
    @State private var showsDetails = false

    var body: some View {
        // Nothing here may read the vault or a number that changes with each sync: that is for
        // `SyncDetails`, which is only there while it is open.
        if let state = sync.state {
            Button { showsDetails.toggle() } label: { Image(systemName: state.icon) }
                .buttonStyle(SidebarIconButtonStyle(color: state.isProblem ? Palette.text : Palette.secondaryText))
                .background(Color(nsColor: state.isProblem ? Palette.warning : .clear), in: RoundedRectangle(cornerRadius: 8))
                .help(state.title)
                .accessibilityLabel("Sync: \(state.title)")
                .popover(isPresented: $showsDetails, arrowEdge: .trailing) {
                    SyncDetails(sync: sync, account: account, state: state) { showsDetails = false }
                }
                .padding(8)
        } else if account.isKeychainSlow {
            KeychainProgress()
                .font(.callout)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .padding(8)
        }
    }
}

extension SyncState {
    /// Whether the user has to do something about it.
    var isProblem: Bool {
        if case .problem = self { return true }
        return false
    }

    var icon: String {
        switch self {
        case .synced: "checkmark.circle"
        case .syncing: "arrow.triangle.2.circlepath"
        case .offline: "wifi.slash"
        case .delayed, .partlySynced, .serverFull: "clock"
        case .problem: "exclamationmark.triangle.fill"
        }
    }
}

/// What the state means, how much is backed up and what the user can do.
struct SyncDetails: View {
    let sync: SyncModel
    let account: AccountFlow
    let state: SyncState
    let close: () -> Void
    /// Nil until the first reading in the background.
    @State private var latest: Backup?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let backup = latest ?? sync.backup()
        VStack(alignment: .leading, spacing: 10) {
            Text(state.title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(state.message(waiting: Int(backup?.waiting ?? 0)))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if let backup {
                Text(backup.summary)
                    .foregroundStyle(Color(nsColor: Palette.secondaryText))
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            action
        }
        .foregroundStyle(Color(nsColor: Palette.text))
        .padding(16)
        .frame(width: 300, alignment: .leading)
        // A sync says when it ends, but not how far it has come.
        .task(id: state) {
            while !Task.isCancelled {
                let new = await sync.backupInBackground()
                if !Task.isCancelled, new != latest { latest = new }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    @ViewBuilder private var action: some View {
        switch state {
        case _ where state.needsSignIn:
            Button("Sign In…") {
                close()
                account.open(.signIn)
                openWindow(id: AccountWindow.id)
            }
        case .problem(.tooLarge(_, let note)):
            Button("Open Note") {
                close()
                sync.showNote(note)
            }
        case .syncing:
            EmptyView()
        default:
            Button("Sync Now") { sync.syncNow() }
        }
    }
}
