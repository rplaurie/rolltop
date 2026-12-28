import Foundation
import RolltopCore
@testable import RolltopNotes

/// A Mac with an empty vault of its own, and stand-ins for its Keychain and the server.
@MainActor
final class TestMac {
    struct TimedOut: Error {}

    private let directory: TemporaryDirectory
    private let settings = SettingsDomain()
    let keys = MemoryKeyStore()
    let store = MemoryAccountStore()
    let client = FakeClient()
    let app: AppModel
    let flow: AccountFlow

    /// Uses `client` for the server, or the stand-in.
    init(client: (any AccountClientProtocol)? = nil) throws {
        directory = try TemporaryDirectory()
        app = AppModel(opener: VaultOpener(vaultURL: directory.url.appending(path: "vault.sqlite"), keyStore: keys))
        app.open()
        flow = AccountFlow(account: AccountModel(
            app: app, client: client ?? self.client, store: store, defaults: settings.defaults
        ))
    }

    func write(_ text: String) throws {
        guard let notes = app.notes else { throw TimedOut() }
        notes.createNote(in: nil)
        if let note = notes.openNoteID { notes.edit(note, text: text) }
        notes.closeNote()
    }

    /// Waits for what the last `submit` began.
    func waitUntilIdle() async { try? await wait { !flow.isWorking } }

    func wait(until condition: () -> Bool) async throws {
        for _ in 0..<6000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TimedOut()
    }
}
