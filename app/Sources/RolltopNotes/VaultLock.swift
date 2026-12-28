import Foundation
import RolltopCore

/// Encrypts the vault key with a password, for the local lock.
public protocol PasswordWrapper: Sendable {
    func wrap(_ key: Data, password: String) throws -> Data
    /// Nil if the password is wrong. Also nil if the data is damaged: then the recovery key
    /// helps, as it does with a forgotten password.
    func unwrap(_ wrapped: Data, password: String) -> Data?
}

/// The real one, in the Rust core. Each call takes about half a second and 256 MiB, so keep
/// it off the main thread.
public struct Argon2Wrapper: PasswordWrapper {
    public init() {}

    public func wrap(_ key: Data, password: String) throws -> Data { try lockVaultKey(password: password, key: key) }
    public func unwrap(_ wrapped: Data, password: String) -> Data? { try? unlockVaultKey(password: password, locked: wrapped) }
}

/// What the key store holds: the vault key itself, or with the local lock on, the key under
/// the user's password.
enum StoredKey {
    case plain(Data)
    case locked(LockedContents)

    struct LockedContents: Codable {
        /// Whose password it is, for the lock screen.
        var name: String
        var wrappedKey: Data
    }

    init(_ stored: Data) {
        // A plain key is 32 random bytes, and never JSON.
        if let contents = try? JSONDecoder().decode(LockedContents.self, from: stored) {
            self = .locked(contents)
        } else {
            self = .plain(stored)
        }
    }
}

/// The vault key together with its locked form, which its password has opened.
struct LockedKey: Equatable, Sendable {
    let name: String
    let key: Data
    /// What the key store holds or is about to hold.
    let stored: Data
}
