import Foundation
import RolltopCore

/// Where the signed-in account is kept between launches.
public protocol AccountStore: Sendable {
    /// The account, or nil if nobody is signed in.
    func load() throws -> AccountSession?
    /// Replaces the account that was there.
    func save(_ session: AccountSession) throws
    func delete() throws
}

/// Keeps the account in the user's login keychain, because its token gives access to it.
public struct KeychainAccountStore: AccountStore {
    private let item = KeychainItem(account: "account", label: "Rolltop account")

    public init() {}

    public func load() throws -> AccountSession? {
        try item.load().flatMap(SavedAccount.session)
    }

    public func save(_ session: AccountSession) throws {
        let data = try SavedAccount.data(session)
        if try item.load() == nil { try item.add(data) } else { try item.update(data) }
    }

    public func delete() throws { try item.delete() }
}

/// The JSON form of an account.
struct SavedAccount: Codable {
    var name: String
    var accountId: String
    var identity: String
    var token: String

    static func data(_ session: AccountSession) throws -> Data {
        try JSONEncoder().encode(SavedAccount(
            name: session.name,
            accountId: session.accountId,
            identity: session.identity,
            token: session.token
        ))
    }

    /// Nil if the data isn't an account. The user then has to sign in again.
    static func session(_ data: Data) -> AccountSession? {
        guard let saved = try? JSONDecoder().decode(SavedAccount.self, from: data) else { return nil }
        return AccountSession(
            name: saved.name,
            accountId: saved.accountId,
            identity: saved.identity,
            token: saved.token
        )
    }
}
