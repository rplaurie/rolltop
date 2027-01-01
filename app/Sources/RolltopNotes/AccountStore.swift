import Foundation
import RolltopCore

/// The two formats used by earlier versions in the Keychain.
public enum StoredAccount: Equatable, Sendable {
    case open(AccountSession)
    /// Encrypted with a key made from the vault key, while the local lock is on. The token
    /// gives access to the account. The identity is a hash of the name and address, so
    /// someone who knows the name could use it to guess the address.
    case sealed(Data)
}

/// Where the signed-in account is kept between launches. Called in the Keychain queue.
/// Ask for the key only after reading, since Lock Now can take it away meanwhile.
public protocol AccountStore: Sendable {
    func load(in queue: KeychainQueue, vaultKey: () -> Data?) throws -> AccountSession?
    func save(_ session: AccountSession, vaultKey: Data) throws
    func delete() throws
}

/// Older versions kept the session in this item. No account operation can write a key.
protocol LegacyAccount: Sendable {
    func take() throws -> Data?
}

struct LegacyKeychainAccount: LegacyAccount {
    func take() throws -> Data? {
        let item = KeychainItem(account: "account", label: "Rolltop account")
        return try item.withoutPrompt {
            let data: Data?
            do {
                data = try item.load()
            } catch {
                // A denied read can still allow removal of the obsolete token.
                try? item.delete()
                throw error
            }
            if data != nil { try item.delete() }
            return data
        }
    }
}

/// The session file alone must not undo a sign-out, even offline. A random id inside
/// the sealed data has to match the separate local record of the last sign-in. An empty
/// record means signed out. Only its absence permits migration from the Keychain.
struct AccountFile: AccountStore {
    private let file: PrivateFile
    private let state: PrivateFile
    private let legacy: any LegacyAccount

    init(beside vault: URL, legacy: any LegacyAccount = LegacyKeychainAccount()) {
        let folder = vault.deletingLastPathComponent()
        file = PrivateFile(url: folder.appending(path: "account"))
        state = PrivateFile(url: folder.appending(path: "account-state"))
        self.legacy = legacy
    }

    func load(in queue: KeychainQueue, vaultKey: () -> Data?) throws -> AccountSession? {
        if let id = try state.load() {
            guard id.count == 16, let sealed = try file.load(), let key = vaultKey(),
                  let plain = try? openSession(vaultKey: key, sealed: sealed),
                  plain.starts(with: id) else { return nil }
            return SavedAccount.session(plain.dropFirst(id.count))
        }
        guard vaultKey() != nil else { return nil }
        // Commit the one-time decision before touching the old item. A denial, crash
        // or failed deletion must never restore an old account on a later launch.
        return try queue.write {
            try state.save(Data())
            guard let data = try? legacy.take(), let key = vaultKey(),
                  let old = SavedAccount.stored(data) else { return nil }
            let session: AccountSession?
            switch old {
            case .open(let saved): session = saved
            case .sealed(let sealed): session = SavedAccount.open(sealed, vaultKey: key)
            }
            guard let session else { return nil }
            try save(session, vaultKey: key)
            return session
        }
    }

    func save(_ session: AccountSession, vaultKey: Data) throws {
        var uuid = UUID().uuid
        let id = withUnsafeBytes(of: &uuid) { Data($0) }
        let sealed = try sealSession(vaultKey: vaultKey, session: id + SavedAccount.data(session))
        try file.save(sealed)
        try state.save(id)
    }

    func delete() throws {
        try state.save(Data())
        // Already signed out, even if a damaged file can't be removed.
        try? file.delete()
    }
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
    /// Missing if the user signed in with a version of Rolltop that didn't keep it.
    var address: String?

    static func data(_ session: AccountSession) throws -> Data {
        try JSONEncoder().encode(SavedAccount(
            name: session.name,
            accountId: session.accountId,
            identity: session.identity,
            token: session.token,
            address: session.address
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
            token: saved.token,
            address: saved.address
        )
    }
}
