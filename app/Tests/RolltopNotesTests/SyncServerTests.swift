import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Synchronization
import Testing

private let server = ProcessInfo.processInfo.environment["ROLLTOP_TEST_SERVER"]

/// The real client, whose syncs a test can take offline.
private final class Connection: AccountClientProtocol {
    let client: AccountClient
    let isOnline = Mutex(true)

    init(url: String) throws { client = try AccountClient.withServer(url: url) }

    func sync(vault: Vault, session: AccountSession, observer: SyncObserver) async throws -> SyncReport {
        guard isOnline.withLock({ $0 }) else { throw SyncError.Offline(message: "") }
        return try await client.sync(vault: vault, session: session, observer: observer)
    }

    func prepareSignUp(name: String, address: String, password: String, vaultKey: Data) async throws -> PendingSignUp {
        try await client.prepareSignUp(name: name, address: address, password: password, vaultKey: vaultKey)
    }

    func signIn(name: String, address: String, password: String) async throws -> SignedIn {
        try await client.signIn(name: name, address: address, password: password)
    }

    func signOut(session: AccountSession) async throws { try await client.signOut(session: session) }

    func changePassword(session: AccountSession, current: String, new: String) async throws -> AccountSession {
        try await client.changePassword(session: session, current: current, new: new)
    }

    func checkPassword(session: AccountSession, password: String) async throws -> Data {
        try await client.checkPassword(session: session, password: password)
    }

    func forgetMasterKey() { client.forgetMasterKey() }

    func resetPassword(name: String, address: String, recoveryKey: String, newPassword: String) async throws -> SignedIn {
        try await client.resetPassword(name: name, address: address, recoveryKey: recoveryKey, newPassword: newPassword)
    }
}

/// Two Macs with one account, syncing with the Worker in `cf dev`.
/// `scripts/test-server.sh swift test …` starts it.
@MainActor
@Suite(.enabled(if: server != nil, "There is no local server. Run this with scripts/test-server.sh."))
struct SyncServerTests {
    private let name = "Sync Test \(UUID().uuidString)"
    private let address = "12 St James’s Square, London"

    /// Syncs a Mac and waits until it's done.
    private func sync(_ mac: TestMac) async throws {
        mac.sync.serverDidChange()
        try await mac.wait { !mac.sync.isRunning }
    }

    private func notes(_ mac: TestMac) throws -> NotesModel { try #require(mac.app.notes) }

    /// Every note's text, and whether it's a conflict copy.
    private func contents(_ mac: TestMac) throws -> [String] {
        let vault = try #require(mac.app.vault)
        return try vault.recentNotes(limit: 100).map {
            try ($0.conflictOf == nil ? "" : "copy: ") + vault.note(id: $0.id).body
        }.sorted()
    }

    private func write(_ text: String, on mac: TestMac) throws {
        let notes = try notes(mac)
        notes.edit(try #require(notes.openNoteID), text: text)
        #expect(notes.save())
    }

    @Test func twoMacs() async throws {
        let connections = try (Connection(url: #require(server)), Connection(url: #require(server)))
        let first = try TestMac(client: connections.0), second = try TestMac(client: connections.1)
        for mac in [first, second] { mac.scheduler = ManualScheduler() }
        #expect(first.sync.state == nil && second.sync.state == nil)
        try first.write("From the first")
        try second.write("From the second")

        // The first sync starts by itself, and puts the notes of both together.
        let account = first.flow.account
        try await account.startSignUp(name: name, address: address, password: "first password")
        try await account.finishSignUp()
        try await first.wait { first.sync.state == .synced }
        try await second.flow.account.signIn(name: name, address: address, password: "first password")
        try await second.wait { second.sync.state == .synced }
        try await sync(first)
        #expect(try contents(first) == ["From the first", "From the second"])
        #expect(try contents(second) == contents(first))

        // The same note is open on both, and only one changes it.
        let id = try #require(notes(first).notes.first { $0.title == "From the first" }?.id)
        for mac in [first, second] { try notes(mac).openNote(id) }
        try write("# From the second Mac", on: second)
        try await sync(second)
        try await sync(first)
        #expect(try notes(first).text == "# From the second Mac")
        #expect(try notes(first).notes.map(\.title).contains("From the second Mac"))

        // Both change it, one of them offline.
        connections.0.isOnline.withLock { $0 = false }
        try write("# Offline", on: first)
        try await sync(first)
        #expect(first.sync.state == .offline)
        #expect(first.sync.waitingChanges() == 1)
        try await Task.sleep(for: .milliseconds(20))
        try write("# Online", on: second)
        try await sync(second)
        connections.0.isOnline.withLock { $0 = true }
        try await sync(first)
        #expect(first.sync.state == .synced)
        #expect(try notes(first).text == "# Online")
        try await sync(second)
        #expect(try contents(first) == ["# Online", "From the second", "copy: # Offline"])
        #expect(try contents(second) == contents(first))
        #expect(try notes(second).notes.filter { $0.conflictOf == id }.count == 1)

        // Deleted on one while the other has it open, and then goes on writing.
        try notes(second).requestDeletion(of: id)
        try notes(second).confirmDeletion()
        try await sync(second)
        try await sync(first)
        #expect(try notes(first).isOpenNoteDeleted)
        #expect(try notes(first).text == "# Online")
        try write("# Back again", on: first)
        #expect(try !notes(first).isOpenNoteDeleted)
        #expect(try notes(first).notes.contains { $0.id == id })
        try await sync(first)
        try await sync(second)
        #expect(try contents(second).contains("# Back again"))

        // A new password on one signs out the other, which can sign in again.
        try await second.flow.account.changePassword(current: "first password", new: "second password")
        try write("# Not lost", on: first)
        try await sync(first)
        #expect(first.sync.state == .problem(.signedOut))
        try await account.signIn(name: name, address: address, password: "second password")
        try await first.wait { !first.sync.isRunning }
        #expect(first.sync.state == .synced)
        try await second.wait { !second.sync.isRunning }
        try await sync(second)
        #expect(try contents(second).contains("# Not lost"))
        #expect(try contents(second) == contents(first))
    }

    @Test func whatOneMacWritesAppearsOnTheOther() async throws {
        let client = try AccountClient.withServer(url: #require(server))
        let macs = try [TestMac(client: client), TestMac(client: client)]
        for mac in macs {
            mac.connect = { try? LiveConnection(client: client, session: $0) }
            _ = mac.sync
        }
        let account = macs[0].flow.account, name = "Live \(UUID().uuidString)"
        try await account.startSignUp(name: name, address: address, password: "first password")
        try await account.finishSignUp()
        try await macs[1].flow.account.signIn(name: name, address: address, password: "first password")
        try await macs[1].wait { macs[1].sync.state == .synced }

        // Nobody asks for a sync here.
        try macs[0].write("Hello")
        try await macs[1].wait { macs[1].app.notes?.notes.map(\.title) == ["Hello"] }
        try await macs[1].flow.account.changePassword(current: "first password", new: "second password")
        try await macs[0].wait { macs[0].sync.state == .problem(.signedOut) }
        try await macs[1].flow.account.signOut()
        try await account.signOut()
    }
}
