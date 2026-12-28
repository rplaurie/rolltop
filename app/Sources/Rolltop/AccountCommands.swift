import RolltopNotes
import SwiftUI

/// The Account menu beside Settings, in the app's own menu.
struct AccountCommands: Commands {
    let flow: AccountFlow
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .appSettings) {
            Menu("Account") {
                if flow.account.signedInName == nil {
                    Button("Sign Up…") { open(.signUp) }
                    Button("Sign In…") { open(.signIn) }
                } else {
                    Button("Change Password…") { open(.changePassword) }
                    Button("Sign Out…") { open(.signOut) }
                }
            }
        }
    }

    private func open(_ screen: AccountFlow.Screen) {
        flow.open(screen)
        openWindow(id: AccountWindow.id)
    }
}
