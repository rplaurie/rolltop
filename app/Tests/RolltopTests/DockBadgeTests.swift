import Foundation
@testable import Rolltop
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

/// The number on the app's icon, with a stand-in for the Dock and made-up letters.
@MainActor
@Suite struct DockBadgeTests {
    @MainActor
    private final class Tile {
        var label: String?
        /// Every label it had, without repetitions.
        private(set) var history: [String?] = []

        func show(_ label: String?) {
            self.label = label
            if history.last != .some(label) { history.append(label) }
        }
    }

    /// The letters in the vault, also after it has been closed and opened again.
    private final class Mail: @unchecked Sendable {
        var letters: [Letter] = []
        var vault: TestVault?

        func open(_ vault: Vault) -> any VaultProtocol {
            letters = self.vault?.mail ?? letters
            let opened = TestVault(vault)
            opened.mail = letters
            self.vault = opened
            return opened
        }
    }

    private let mac: TestMac
    private let mail = Mail()
    private let tile = Tile()
    private let badge: DockBadge
    private var notes: NotesModel { get throws { try #require(mac.app.notes) } }

    /// The app has opened, and nobody is signed in.
    init() throws {
        mac = try TestMac()
        mac.app.contents = { [mail] in mail.open($0) }
        badge = DockBadge(letters: mac.letters) { [tile] in tile.show($0) }
    }

    /// The notes move to the account's key, so the vault opens again.
    private func signIn() async throws {
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
        try await settle()
    }

    /// Lets the badge follow what has just changed.
    private func settle() async throws {
        try await mac.wait { !mac.letters.isExchanging }
        for _ in 0..<20 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(20))
    }

    private func arrive(_ letters: [Letter]) async throws {
        try #require(mail.vault).mail += letters
        try notes.takeInLetters()
        try await settle()
    }

    @Test func nothingAtLaunch() async throws {
        #expect(tile.history == [nil])
        try await signIn()
        #expect(tile.history == [nil])
    }

    @Test func unreadLettersAtLaunch() async throws {
        mail.letters = [letter("New"), letter("Old", isRead: true), letter("Mine", in: .sent)]
        try await signIn()
        #expect(tile.label == "1")
    }

    @Test func lettersArriveAndAreRead() async throws {
        try await signIn()
        let first = letter("One")
        try await arrive([first])
        #expect(tile.label == "1")
        // Several at once change it once.
        try await arrive([letter("Two"), letter("Three"), letter("Four")])
        #expect(tile.history == [nil, "1", "4"])

        try notes.selectSidebar(.inbox)
        try notes.mailbox.open(first.entry.id)
        try await settle()
        #expect(tile.label == "3")

        // The rest is read on another Mac, one by one.
        for (count, label) in [(1, "2"), (2, "1"), (3, nil)] {
            try #require(mail.vault).mail[count].entry.isRead = true
            try notes.takeInSyncedChanges()
            try await settle()
            #expect(tile.label == label)
        }
    }

    @Test func deletingAnUnreadLetter() async throws {
        try await signIn()
        let unread = letter("One")
        try await arrive([unread])
        try notes.mailbox.requestDeletion(of: .letter(unread.entry))
        try notes.mailbox.confirmDeletion()
        try await settle()
        #expect(tile.history == [nil, "1", nil])
    }

    @Test func manyLettersShowThePlainNumber() async throws {
        try await signIn()
        try await arrive((1...1234).map { letter("\($0)") })
        #expect(tile.label == "1234")
    }

    @Test func lockingAndUnlocking() async throws {
        try await signIn()
        try await mac.flow.account.turnOnLock(password: "password")
        try await arrive([letter("One"), letter("Two")])
        #expect(tile.label == "2")

        try mac.flow.account.lockNow()
        try await settle()
        #expect(tile.label == nil)

        #expect(await mac.flow.unlock(password: "password") == nil)
        try await settle()
        #expect(tile.label == "2")
        // It still follows them.
        try await arrive([letter("Three")])
        #expect(tile.label == "3")
    }

    @Test func anotherVault() async throws {
        try await signIn()
        try await arrive([letter("One"), letter("Two")])
        let old = try notes
        try #require(mail.vault).mail = [letter("Other")]
        _ = try await mac.app.useVaultKey(Data(repeating: 3, count: 32))
        try await settle()
        #expect(try notes !== old)
        #expect(tile.label == "1")
        try await arrive([letter("Another")])
        #expect(tile.label == "2")
    }

    /// The letters stay in the Inbox.
    @Test func signingOutAndIn() async throws {
        try await signIn()
        try await arrive([letter("One")])
        #expect(tile.label == "1")
        try await mac.flow.account.signOut()
        try await settle()
        #expect(mac.letters.unreadCount == 1)
        #expect(tile.label == nil)
        try await signIn()
        #expect(tile.label == "1")
    }
}
