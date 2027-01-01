import RolltopNotes
import SwiftUI

/// The Account menu beside Settings, in the app's own menu.
struct AccountCommands: Commands {
    let flow: AccountFlow
    let sync: SyncModel
    let lockNow: () -> Void
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .appSettings) {
            Menu("Account") {
                if flow.account.lockedName != nil {
                    Button("Sign In…") { open(.signIn) }
                } else if flow.account.signedInName == nil {
                    Button("Sign Up…") { open(.signUp) }
                    Button("Sign In…") { open(.signIn) }
                } else {
                    Button("Sync Now") { sync.syncNow() }
                    Divider()
                    if sync.state?.needsSignIn == true { Button("Sign In Again…") { open(.signIn) } }
                    if let letters = flow.letters {
                        Button("Macs with Letters…") {
                            openWindow(id: RootView.sceneID)
                            letters.sheet = .macs
                        }
                    }
                    Button("Change Password…") { open(.changePassword) }
                    Button("Sign Out…") { open(.signOut) }
                }
            }
            if flow.account.isLockOn {
                Button("Lock Now", action: lockNow)
                    .keyboardShortcut("l")
                    .disabled(flow.account.lockedName != nil || flow.account.isWorking)
            }
        }
    }

    private func open(_ screen: AccountFlow.Screen) {
        flow.open(screen)
        openWindow(id: AccountWindow.id)
    }
}
