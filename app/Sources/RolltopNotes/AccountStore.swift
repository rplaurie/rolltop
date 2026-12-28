import Foundation
import RolltopCore

/// The signed-in account, as it is kept.
public enum StoredAccount: Equatable, Sendable {
    case open(AccountSession)
    /// Encrypted with a key made from the vault key, while the local lock is on. The token
    /// gives access to the account. The identity is a hash of the name and address, so
    /// someone who knows the name could use it to guess the address.
    case sealed(Data)
}

/// Where the signed-in account is kept between launches.
public protocol AccountStore: Sendable {
    /// The account, or nil if nobody is signed in.
    func load() throws -> StoredAccount?
    /// Replaces the account that was there.
    func save(_ account: StoredAccount) throws
    func delete() throws
}

/// Keeps the account in the user's login keychain, because its token gives access to it.
public struct KeychainAccountStore: AccountStore {
    private let item = KeychainItem(account: "account", label: "Rolltop account")

    public init() {}

    public func load() throws -> StoredAccount? {
        try item.load().flatMap(SavedAccount.stored)
    }

    public func save(_ account: StoredAccount) throws {
        let data = try SavedAccount.data(account)
        if try item.load() == nil { try item.add(data) } else { try item.update(data) }
    }

    public func delete() throws { try item.delete() }
}

/// The JSON form of an account. A sealed one has this form too, inside.
struct SavedAccount: Codable {
    private struct Sealed: Codable {
        var sealed: Data
    }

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

    static func data(_ account: StoredAccount) throws -> Data {
        switch account {
        case .open(let session): try data(session)
        case .sealed(let sealed): try JSONEncoder().encode(Sealed(sealed: sealed))
        }
    }

    /// Nil if the data is neither.
    static func stored(_ data: Data) -> StoredAccount? {
        if let sealed = try? JSONDecoder().decode(Sealed.self, from: data) { return .sealed(sealed.sealed) }
        return session(data).map(StoredAccount.open)
    }

    static func seal(_ session: AccountSession, vaultKey: Data) throws -> StoredAccount {
        .sealed(try sealSession(vaultKey: vaultKey, session: data(session)))
    }

    /// Nil if the vault key is another one.
    static func open(_ sealed: Data, vaultKey: Data) -> AccountSession? {
        (try? openSession(vaultKey: vaultKey, sealed: sealed)).flatMap(session)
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
