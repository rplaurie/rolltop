import CryptoKit
import Foundation
import LocalAuthentication
import Synchronization

/// The Secure Enclave and the Touch ID prompt. All but `cancel` can take a while, so keep them
/// off the main thread.
public protocol FingerprintEnclave: Sendable {
    /// Shows no prompt.
    func status() -> FingerprintStatus
    /// Encrypts to a new key in the Secure Enclave, which takes one of the fingerprints that
    /// are enrolled now. Shows no prompt. `info` isn't encrypted, but opening takes the same.
    func seal(_ secret: Data, info: Data) throws -> Data
    /// Shows the Touch ID prompt, and then decrypts.
    func open(_ sealed: Data, info: Data) async throws(FingerprintError) -> Data
    /// Closes a prompt that is still open. Doesn't wait for that.
    func cancel()
}

public struct FingerprintStatus: Sendable {
    /// Whether Touch ID can be used right now. Not while the lid is closed, for example.
    public var isUsable: Bool
    /// Changes when a fingerprint is added or removed. Nil if it isn't known.
    public var fingerprints: Data?

    public init(isUsable: Bool, fingerprints: Data?) {
        self.isUsable = isUsable
        self.fingerprints = fingerprints
    }
}

public enum FingerprintError: Error {
    case cancelled, notRecognized, lockedOut, unavailable
    /// The fingerprint was right, but the Secure Enclave didn't let the key be used. It may the
    /// next time.
    case refused
    /// The key was used, but this isn't something that `seal` made with it.
    case damaged
}

/// The Touch ID copy of the vault key: an extra way to open the local lock. The password and
/// the Keychain items work without it, so losing it never matters.
///
/// It is a file and not a Keychain item. An item that takes a fingerprint needs a provisioning
/// profile, and so an Apple Developer account. The key in the Secure Enclave needs neither. The
/// file has its encrypted form, which only this Mac's Secure Enclave can use.
///
/// A copy belongs to one `LockedKey.stored`. That has a new salt whenever the lock changes, so
/// Rolltop never accepts a copy from before the change, even if it couldn't delete the file.
/// That is a rule of Rolltop's and not of the Secure Enclave: the vault key stays the same, so
/// on this Mac, with an enrolled finger, another program can still decrypt an old file.
public struct TouchIDUnlock: Sendable {
    let enclave: any FingerprintEnclave
    let store: any TouchIDStore

    public init(enclave: any FingerprintEnclave, store: any TouchIDStore) {
        self.enclave = enclave
        self.store = store
    }

    /// The real one, with its file beside the vault.
    public static func beside(_ vaultURL: URL) -> TouchIDUnlock {
        TouchIDUnlock(
            enclave: SecureEnclaveFingerprints(),
            store: TouchIDFile(url: vaultURL.deletingLastPathComponent().appending(path: "touch-id.json"))
        )
    }

    /// Finds out whether there is a copy that can open the lock, without a prompt. Deletes one
    /// that belongs to an earlier lock or to other fingerprints. If that fails, it still doesn't
    /// count, and the next check tries again. Keep this off the main thread.
    ///
    /// `lock` gives the locked key as it is stored. It is called only if there is a copy, because
    /// it may ask the Keychain.
    func check(lock: () async -> Data?) async -> TouchIDCheck {
        let status = enclave.status()
        var check = TouchIDCheck(isUsable: status.isUsable)
        guard let copy = copy(), let stored = await lock() else { return check }
        check.lock = stored
        if !copy.belongs(to: stored) {
            try? store.delete()
        } else if let fingerprints = status.fingerprints, fingerprints != copy.fingerprints {
            try? store.delete()
            check.haveFingerprintsChanged = true
        } else {
            check.copy = copy
        }
        return check
    }

    /// Makes and stores a copy for `lock`. Shows no prompt. Returns why it didn't work.
    func turnOn(for lock: LockedKey) -> TouchIDFailure? {
        // Before the key is made. If the fingerprints change right now, Touch ID goes off again.
        let status = enclave.status()
        guard status.isUsable, let fingerprints = status.fingerprints else { return .unavailable }
        do {
            try save(lock, fingerprints: fingerprints)
            return nil
        } catch {
            return .notTurnedOn(error.localizedDescription)
        }
    }

    /// Returns why it didn't work.
    func turnOff() -> TouchIDFailure? {
        do {
            try store.delete()
            return nil
        } catch {
            return .notTurnedOff(error.localizedDescription)
        }
    }

    /// Nil if there is none, or if it can't be read.
    private func copy() -> TouchIDCopy? {
        guard let data = try? store.load() else { return nil }
        return try? JSONDecoder().decode(TouchIDCopy.self, from: data)
    }

    private func save(_ lock: LockedKey, fingerprints: Data) throws {
        let digest = TouchIDCopy.digest(lock.stored)
        let sealed = try enclave.seal(lock.key, info: TouchIDCopy.info(digest))
        try store.save(JSONEncoder().encode(TouchIDCopy(lock: digest, fingerprints: fingerprints, sealed: sealed)))
    }

    /// Shows the prompt. The key hasn't opened anything yet, so it may be a wrong one.
    func open(_ copy: TouchIDCopy) async throws(FingerprintError) -> Data {
        try await enclave.open(copy.sealed, info: TouchIDCopy.info(copy.lock))
    }
}

/// What `TouchIDUnlock.check` finds.
struct TouchIDCheck: Sendable {
    /// Whether Touch ID can be used right now.
    var isUsable = false
    /// Set if it can open the lock.
    var copy: TouchIDCopy?
    /// The locked key as it is stored, if that had to be known.
    var lock: Data?
    var haveFingerprintsChanged = false
}

struct TouchIDCopy: Codable, Equatable {
    /// The hash of the `LockedKey.stored` that this belongs to.
    var lock: Data
    /// `FingerprintStatus.fingerprints` when this was made.
    var fingerprints: Data
    var sealed: Data

    func belongs(to stored: Data) -> Bool { lock == Self.digest(stored) }

    static func digest(_ stored: Data) -> Data { Data(SHA256.hash(data: stored)) }
    static func info(_ digest: Data) -> Data { Data("rolltop touch id 1".utf8) + digest }
}

/// Why Touch ID didn't unlock the notes, or couldn't be turned on or off.
public enum TouchIDFailure: Error, Equatable {
    case cancelled, notRecognized, lockedOut, unavailable
    /// Touch ID has turned itself off, because of other fingerprints.
    case fingerprintsChanged
    /// A fingerprint was accepted, but the notes didn't open with it.
    case didNotOpen
    /// The copy has turned out to be of no use twice, so Touch ID has turned itself off.
    case turnedOff
    case notTurnedOn(String)
    case notTurnedOff(String)
    /// The user went on in another way while the prompt was open. Nothing to say.
    case superseded

    public var message: String {
        switch self {
        case .cancelled: "Touch ID was cancelled. Type your password, or try again."
        case .notRecognized: "Touch ID didn’t recognise your fingerprint. Type your password, or try again."
        case .lockedOut:
            "Touch ID is blocked after too many attempts. Type your password. Touch ID works again once you’ve unlocked your Mac with its own password."
        case .unavailable: "Touch ID can’t be used right now. Type your password."
        case .fingerprintsChanged:
            "Touch ID is off, because the fingerprints on this Mac seem to have changed. Your password still works. To use Touch ID again, turn it on in Settings."
        case .didNotOpen: "Touch ID couldn’t unlock your notes this time. Type your password, or try again. If this keeps happening, turn Touch ID off in Settings."
        case .turnedOff:
            "Touch ID is off, because it couldn’t unlock your notes. Your password still works. To use Touch ID again, turn it on in Settings."
        case .notTurnedOn(let reason): "Touch ID couldn’t be turned on. \(reason)"
        case .notTurnedOff(let reason): "Touch ID couldn’t be turned off, so it can still unlock your notes. \(reason)"
        case .superseded: ""
        }
    }
}

// MARK: The file

/// Where the Touch ID copy is kept.
public protocol TouchIDStore: Sendable {
    /// Nil if there is none.
    func load() throws -> Data?
    /// Replaces the one that was there.
    func save(_ copy: Data) throws
    /// Does nothing if there is none.
    func delete() throws
}

/// Keeps it in a file that only the user can read, and that backups leave out.
struct TouchIDFile: TouchIDStore {
    let url: URL
    /// Has a new copy until it is complete.
    private var newURL: URL { url.deletingLastPathComponent().appending(path: ".new-\(url.lastPathComponent)") }

    func load() throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    func save(_ copy: Data) throws {
        try remove(newURL)
        var new = newURL
        guard FileManager.default.createFile(atPath: new.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try new.setResourceValues(values)
            let file = try FileHandle(forWritingTo: new)
            try file.write(contentsOf: copy)
            try file.close()
            guard rename(new.path, url.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        } catch {
            try? remove(newURL)
            throw error
        }
    }

    func delete() throws {
        // There is one only after a crash.
        try? remove(newURL)
        try remove(url)
    }

    private func remove(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {}
    }
}

// MARK: The Secure Enclave

/// The real one. Tests can only use `seal`: everything else needs a finger or depends on the Mac.
final class SecureEnclaveFingerprints: FingerprintEnclave {
    private typealias EnclaveKey = SecureEnclave.P256.KeyAgreement.PrivateKey

    private struct Sealed: Codable {
        /// The private key, encrypted by the Secure Enclave for itself.
        var enclaveKey: Data
        var encapsulatedKey: Data
        var box: Data
    }

    /// LAContext may be used from any thread, but doesn't say so to Swift.
    private struct Prompt: @unchecked Sendable {
        let context = LAContext()
    }

    private static let policy = LAPolicy.deviceOwnerAuthenticationWithBiometrics
    private static var suite: HPKE.Ciphersuite { .P256_SHA256_AES_GCM_256 }
    private let prompt = Mutex<Prompt?>(nil)

    func status() -> FingerprintStatus {
        let context = LAContext()
        var error: NSError?
        let isUsable = context.canEvaluatePolicy(Self.policy, error: &error)
            && context.biometryType == .touchID && SecureEnclave.isAvailable
        // No fingerprints at all are also other ones than before.
        let hasNone = (error as? LAError)?.code == .biometryNotEnrolled
        return FingerprintStatus(isUsable: isUsable, fingerprints: hasNone ? Data() : context.domainState.biometry.stateHash)
    }

    func seal(_ secret: Data, info: Data) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .biometryCurrentSet], &error
        ) else { throw error?.takeRetainedValue() ?? CocoaError(.featureUnsupported) }
        let key = try EnclaveKey(accessControl: access)
        var sender = try HPKE.Sender(recipientKey: key.publicKey, ciphersuite: Self.suite, info: info)
        let box = try sender.seal(secret)
        return try JSONEncoder().encode(Sealed(
            enclaveKey: key.dataRepresentation, encapsulatedKey: sender.encapsulatedKey, box: box
        ))
    }

    func open(_ sealed: Data, info: Data) async throws(FingerprintError) -> Data {
        let new = Prompt(), context = new.context
        context.localizedCancelTitle = "Use Password"
        // No second button, which would do the same.
        context.localizedFallbackTitle = ""
        cancel()
        prompt.withLock { $0 = new }
        defer { context.invalidate() }
        do {
            // macOS puts “Rolltop is trying to” before this.
            try await context.evaluatePolicy(Self.policy, localizedReason: "unlock your notes")
        } catch {
            throw Self.reason(for: error, isUsable: status().isUsable)
        }
        // This can wait for the user, so not on one of the few threads for async functions.
        return try await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Result { () throws(FingerprintError) in
                    try self.decrypt(sealed, info: info, with: new)
                })
            }
        }.get()
    }

    private func decrypt(_ sealed: Data, info: Data, with prompt: Prompt) throws(FingerprintError) -> Data {
        guard let sealed = try? JSONDecoder().decode(Sealed.self, from: sealed) else { throw .damaged }
        // This uses the key.
        func recipient() throws -> HPKE.Recipient {
            let key = try EnclaveKey(dataRepresentation: sealed.enclaveKey, authenticationContext: prompt.context)
            return try HPKE.Recipient(
                privateKey: key, ciphersuite: Self.suite, info: info, encapsulatedKey: sealed.encapsulatedKey
            )
        }
        var opened: HPKE.Recipient
        do {
            // The key should take the fingerprint from the context, without asking again.
            prompt.context.interactionNotAllowed = true
            opened = try recipient()
        } catch {
            // If it doesn't, it may ask for itself. That takes a second touch.
            prompt.context.interactionNotAllowed = false
            prompt.context.localizedReason = "unlock your notes"
            do {
                opened = try recipient()
            } catch {
                throw Self.keyReason(for: error, isUsable: status().isUsable)
            }
        }
        do {
            return try opened.open(sealed.box)
        } catch {
            throw .damaged
        }
    }

    func cancel() {
        let open = prompt.withLock { prompt in
            defer { prompt = nil }
            return prompt
        }
        guard let open else { return }
        DispatchQueue.global(qos: .userInitiated).async { open.context.invalidate() }
    }

    /// Why the key couldn't be used. What isn't about the prompt says nothing certain, so it
    /// never counts as damage.
    static func keyReason(for error: any Error, isUsable: Bool) -> FingerprintError {
        error is LAError ? reason(for: error, isUsable: isUsable) : .refused
    }

    /// With the lid closed, macOS says that the prompt was cancelled.
    static func reason(for error: any Error, isUsable: Bool) -> FingerprintError {
        switch (error as? LAError)?.code {
        case .biometryLockout: .lockedOut
        case .authenticationFailed: .notRecognized
        case .userCancel, .userFallback: .cancelled
        case .systemCancel, .appCancel: isUsable ? .cancelled : .unavailable
        default: .unavailable
        }
    }
}
