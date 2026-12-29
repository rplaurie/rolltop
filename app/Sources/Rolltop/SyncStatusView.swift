import RolltopEditor
import RolltopNotes
import SwiftUI

/// How syncing is going, in one quiet line below the sidebar. A click shows more. Without
/// an account there is nothing. While the Keychain takes a while to say whether there is one, the
/// line says that.
struct SyncStatusView: View {
    let sync: SyncModel
    let account: AccountFlow
    @State private var showsDetails = false

    var body: some View {
        if let state = sync.state {
            Button { showsDetails.toggle() } label: {
                Label(state.title, systemImage: icon(for: state))
                    .font(.callout)
                    .foregroundStyle(Color(nsColor: isProblem(state) ? Palette.text : Palette.secondaryText))
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: isProblem(state) ? Palette.warning : .clear), in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(8)
            .background(Color(nsColor: Palette.sidebar))
            .accessibilityLabel("Sync: \(state.title)")
            .popover(isPresented: $showsDetails, arrowEdge: .trailing) {
                SyncDetails(sync: sync, account: account, state: state) { showsDetails = false }
            }
        } else if account.isKeychainSlow {
            KeychainProgress()
                .font(.callout)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color(nsColor: Palette.sidebar))
        }
    }

    private func isProblem(_ state: SyncState) -> Bool {
        if case .problem = state { return true }
        return false
    }

    private func icon(for state: SyncState) -> String {
        switch state {
        case .synced: "checkmark.circle"
        case .syncing: "arrow.triangle.2.circlepath"
        case .offline: "wifi.slash"
        case .delayed, .partlySynced, .serverFull: "clock"
        case .problem: "exclamationmark.circle"
        }
    }
}

/// What the state means and what the user can do.
struct SyncDetails: View {
    let sync: SyncModel
    let account: AccountFlow
    let state: SyncState
    let close: () -> Void
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(state.title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(state.message(waiting: sync.waitingChanges()))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            action
        }
        .foregroundStyle(Color(nsColor: Palette.text))
        .padding(16)
        .frame(width: 300, alignment: .leading)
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
