import Foundation
import Observation
import RolltopCore

/// The letters, drafts and contacts in the vault, which the `MailboxModel`s of all windows share.
@MainActor
@Observable
final class VaultLetters {
    private(set) var inbox: [LetterEntry] = []
    private(set) var sent: [LetterEntry] = []
    private(set) var drafts: [DraftEntry] = []
    /// Whether a letter that is being written has changed a draft since `drafts` was read.
    @ObservationIgnored var areDraftsOutdated = false
    private(set) var unreadCount = 0
    private(set) var contacts: [Contact] = []

    /// See the properties of `MailboxModel` with these names.
    @ObservationIgnored var onSync: () -> Void = {}
    @ObservationIgnored var waiting: () -> [WaitingLetter] = { [] }
    @ObservationIgnored var readWaiting: (UUID) throws -> String = { _ in throw LettersError.NotFound }
    @ObservationIgnored var discardWaiting: (UUID) throws -> Void = { _ in throw LettersError.NotFound }

    @ObservationIgnored let vault: any VaultProtocol

    init(vault: any VaultProtocol) { self.vault = vault }

    /// Reads again what has changed.
    func read(_ changes: VaultChanges) throws {
        // The names on letters and drafts, and which letter is someone's first, come from the contacts.
        if changes.letters || changes.contacts {
            update(\.inbox, to: try vault.letters(mailbox: .inbox))
            update(\.sent, to: try vault.letters(mailbox: .sent))
        }
        if changes.drafts || changes.contacts {
            update(\.drafts, to: try vault.drafts())
            areDraftsOutdated = false
        }
        if changes.contacts { update(\.contacts, to: try vault.contacts()) }
        if changes.letters { update(\.unreadCount, to: Int(try vault.unreadLetters())) }
    }

    /// Most syncs change no letters, and then nothing needs to be drawn again.
    private func update<Value: Equatable>(_ part: ReferenceWritableKeyPath<VaultLetters, Value>, to new: Value) {
        if new != self[keyPath: part] { self[keyPath: part] = new }
    }
}
