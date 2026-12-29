import Foundation
import RolltopNotes

/// Stands in for the Secure Enclave and the Touch ID prompt.
final class FakeEnclave: FingerprintEnclave, @unchecked Sendable {
    struct Broken: LocalizedError {
        var errorDescription: String? { "The Secure Enclave is broken." }
    }

    private struct Sealed: Codable {
        var fingerprints, info, secret: Data
    }

    var isUsable = true
    var fingerprints: Data? = Data("one finger".utf8)
    var cannotSeal = false
    /// What the user or macOS does at the prompt, unless it takes the fingerprint.
    var error: FingerprintError?
    /// What comes out instead of the secret.
    var wrongSecret: Data?
    /// Runs while the prompt is open.
    var duringPrompt: @MainActor () async -> Void = {}
    private(set) var prompts = 0
    private(set) var cancels = 0
    /// Whether anything but `cancel` ran on the main thread, which it would hold up.
    private(set) var wasOnMainThread = false
    /// If set, asking macOS takes until this is signalled.
    var statusWaits: DispatchSemaphore?

    /// The Secure Enclave and the fingerprints stay.
    func relaunched() -> FakeEnclave {
        let enclave = FakeEnclave()
        (enclave.isUsable, enclave.fingerprints) = (isUsable, fingerprints)
        return enclave
    }

    private func noteThread() { if Thread.isMainThread { wasOnMainThread = true } }

    func status() -> FingerprintStatus {
        noteThread()
        statusWaits?.wait()
        return FingerprintStatus(isUsable: isUsable, fingerprints: fingerprints)
    }

    func seal(_ secret: Data, info: Data) throws -> Data {
        noteThread()
        if cannotSeal { throw Broken() }
        return try JSONEncoder().encode(Sealed(fingerprints: fingerprints ?? Data(), info: info, secret: secret))
    }

    func open(_ sealed: Data, info: Data) async throws(FingerprintError) -> Data {
        prompts += 1
        await duringPrompt()
        if let error { throw error }
        guard let sealed = try? JSONDecoder().decode(Sealed.self, from: sealed),
              sealed.fingerprints == fingerprints, sealed.info == info else { throw .damaged }
        return wrongSecret ?? sealed.secret
    }

    func cancel() { cancels += 1 }
}

/// Stands in for the file with the Touch ID copy.
final class MemoryTouchIDStore: TouchIDStore, @unchecked Sendable {
    var copy: Data?
    var cannotLoad = false
    var cannotSave = false
    var cannotDelete = false

    /// Whether anything ran on the main thread, which it would hold up.
    private(set) var wasOnMainThread = false

    init(copy: Data? = nil) { self.copy = copy }

    private func noteThread() { if Thread.isMainThread { wasOnMainThread = true } }

    func load() throws -> Data? {
        noteThread()
        if cannotLoad { throw MemoryKeyStore.Denied() }
        return copy
    }

    func save(_ copy: Data) throws {
        noteThread()
        if cannotSave { throw MemoryKeyStore.Denied() }
        self.copy = copy
    }

    func delete() throws {
        noteThread()
        if cannotDelete { throw MemoryKeyStore.Denied() }
        copy = nil
    }
}
