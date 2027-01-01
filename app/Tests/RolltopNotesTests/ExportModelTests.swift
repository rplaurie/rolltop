import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Synchronization
import System
import Testing

/// Starting, following and stopping an export.
@MainActor
@Suite struct ExportModelTests {
    private let mac: TestMac
    private let directory: TemporaryDirectory
    private let model: ExportModel
    private var notes: NotesModel { get throws { try #require(mac.app.notes) } }
    private var file: URL { directory.url.appending(path: "export.zip") }

    init() throws {
        mac = try TestMac()
        directory = try TemporaryDirectory()
        model = ExportModel(app: mac.app, composers: mac.composers)
    }

    private func contents(_ name: String) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/unzip")
        process.arguments = ["-p", file.path, "*/\(name)"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        return String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
    }

    @Test func withoutAnAccountAndWithUnsavedWords() async throws {
        try mac.write("First")
        try notes.createNote(in: nil)
        try notes.edit(#require(notes.openNoteID), text: "Still typing")
        #expect(model.canExport && !model.isLocked)
        await model.export(to: file)
        #expect(model.state == .finished(ExportSummary(notes: 2), file))
        #expect(try contents("Still typing.md") == "Still typing")
        #expect(try notes.text == "Still typing")
        #expect(model.canExport)
    }

    @Test func aReplyThatIsBeingWritten() async throws {
        mac.composer.start(.reply(letter("Hello").entry))
        mac.composer.edit("# Re: Hello\n\nDraft", generation: mac.composer.generation)
        await model.export(to: file)
        #expect(model.state == .finished(ExportSummary(notes: 0, letters: 1), file))
        #expect(try contents("Re- Hello.md").hasSuffix("# Re: Hello\n\nDraft"))
    }

    /// The export has the note and the changed copy. The letter stays open, and what the user
    /// types next goes into the same draft.
    @Test func aChangedLetterThatIsOpen() async throws {
        try mac.write("# Hello\n\nBen")
        let id = try #require(notes.notes.first?.id)
        mac.composer.start(.note(id))
        await model.export(to: file)
        #expect(model.state == .finished(ExportSummary(notes: 1), file))

        mac.composer.edit("# Dear Ben\n\nBen, changed", generation: mac.composer.generation)
        await model.export(to: file)
        #expect(model.state == .finished(ExportSummary(notes: 1, letters: 1), file))
        #expect(try contents("Hello.md") == "# Hello\n\nBen")
        #expect(try contents("Dear Ben.md").hasSuffix("# Dear Ben\n\nBen, changed"))
        #expect(mac.composer.source == .note(id) && mac.composer.text == "# Dear Ben\n\nBen, changed")

        mac.composer.edit("# Dear Ben\n\nBen, changed again", generation: mac.composer.generation)
        #expect(mac.composer.leave())
        await model.export(to: file)
        #expect(model.state == .finished(ExportSummary(notes: 1, letters: 1), file))
        #expect(try contents("Dear Ben.md").hasSuffix("# Dear Ben\n\nBen, changed again"))
    }

    /// They wait on this Mac, whoever is signed in now.
    @Test func unsentLettersOfAnAccountThatWasSignedOut() async throws {
        let vault = try #require(mac.app.vault)
        let bytes = String(repeating: "A", count: 43)
        let session = AccountSession(
            name: "Ada", accountId: String(bytes.prefix(22)), identity: bytes, token: bytes, address: "12 Shady Lane, London"
        )
        // Writing doesn't use the network.
        let letters = try Letters(client: AccountClient(), vault: vault, session: session)
        _ = try letters.write(to: .person(name: "Benjamin", address: "12 St James’s Square"), title: "Hello", body: "# Hello\n\nBen")
        await model.export(to: file)
        #expect(model.state == .finished(ExportSummary(letters: 1), file))
        let text = try contents("Hello (not sent).md")
        #expect(text.hasPrefix("- To: Benjamin\n- Written: ") && text.hasSuffix("\n- Not sent yet\n\n---\n\n# Hello\n\nBen"))
        // The vault never had the address, only a hash.
        #expect(!text.contains("James"))
    }

    /// Nothing that opens the vault or the account is in the file, nor who the others' accounts are.
    @Test func noKeysOrAccounts() async throws {
        let password = "a long password"
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: password)
        let session = AccountSession(
            name: "Ada", accountId: String(repeating: "B", count: 21) + "A", identity: String(repeating: "C", count: 42) + "A",
            token: String(repeating: "D", count: 42) + "A", address: "12 Shady Lane, London"
        )
        let answered = String(repeating: "E", count: 21) + "A"
        let vault = try #require(mac.app.vault)
        let letters = try Letters(client: AccountClient(), vault: vault, session: session)
        _ = try letters.write(to: .person(name: "Benjamin", address: "12 St James’s Square"), title: "Waiting", body: "# Waiting")
        let answer = LetterAnswer(letter: UUID(), contact: UUID(), name: "Cleo", accountId: answered)
        let draft = try vault.saveDraft(id: nil, loadedBody: "", title: "Draft", body: "# Draft", answers: answer).entry.id
        try mac.write("Note")
        try await mac.flow.account.turnOnLock(password: password)
        await model.export(to: file)
        #expect(model.state == .finished(ExportSummary(notes: 1, letters: 2), file))

        // The names and dates in the file aren't compressed, but the texts are.
        let exported = try Data(contentsOf: file) + Data(contents("*").utf8)
        for text in ["Note", "# Waiting", "# Draft", "Benjamin", "Cleo"] {
            #expect(exported.range(of: Data(text.utf8)) != nil, "\(text)")
        }
        let stored = try #require(mac.store.account)
        guard case .sealed(let sealed) = stored else { Issue.record("The account isn't locked"); return }
        var secrets = [session.accountId, session.identity, session.token, answered, password, "James", "Shady"].map { Data($0.utf8) }
        for id in [answer.letter, try #require(answer.contact), draft] { secrets.append(Data(id.uuidString.utf8)) }
        for data in [accountKey, try #require(mac.keys.key), sealed] + secrets {
            let base64 = data.base64EncodedString().replacing("=", with: "")
            let forms = [
                data, Data(base64.utf8), Data(base64.replacing("+", with: "-").replacing("/", with: "_").utf8),
                Data(data.map { String(format: "%02x", $0) }.joined().utf8),
            ]
            for form in forms { #expect(exported.range(of: form) == nil) }
        }
    }

    @Test func anOpenNoteThatCantBeSaved() async throws {
        mac.app.vault?.close()
        let vault = try TestVault(Vault.open(path: directory.url.appending(path: "v").path, key: Data(repeating: 1, count: 32)))
        let mac = try TestMac()
        mac.app.contents = { _ in vault }
        _ = try await mac.app.useVaultKey(Data(repeating: 3, count: 32))
        let notes = try #require(mac.app.notes)
        notes.createNote(in: nil)
        vault.updateError = .Storage(message: "disk full")
        try notes.edit(#require(notes.openNoteID), text: "Words")
        let model = ExportModel(app: mac.app, composers: mac.composers)
        await model.export(to: file)
        guard case .failed(let message) = model.state else { Issue.record("exported"); return }
        #expect(message.contains("couldn’t be saved, so nothing was exported") && message.contains("disk full"))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(notes.text == "Words")
    }

    @Test func lockedNotes() async throws {
        try mac.write("Secret")
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
        try await mac.flow.account.turnOnLock(password: "password")
        #expect(model.canExport)
        try mac.flow.account.lockNow()
        #expect(model.isLocked && !model.canExport)
        await model.export(to: file)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(await mac.unlock(password: "password") == nil)
        #expect(model.canExport)
        await model.export(to: file)
        #expect(model.state == .finished(ExportSummary(notes: 1), file))
    }

    /// Exports three notes, and does something while the first one is read. The export waits
    /// for that, off the main thread.
    private func interrupt(_ action: @escaping @MainActor () throws -> Void) async throws {
        for title in ["a", "b", "c"] { try mac.write(title) }
        let reached = Mutex(0)
        let goOn = DispatchSemaphore(value: 0)
        mac.app.contents = {
            let vault = TestVault($0)
            vault.onNote = { @Sendable _ in
                #expect(!Thread.isMainThread)
                if reached.withLock({ $0 += 1; return $0 }) == 1 { goOn.wait() }
            }
            return vault
        }
        let export = Task { await model.export(to: file) }
        try await mac.wait { reached.withLock { $0 } == 1 }
        #expect(model.isExporting && !model.canExport)
        do {
            defer { goOn.signal() }
            try action()
        }
        await export.value
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func cancelling() async throws {
        try await interrupt { model.cancel() }
        #expect(model.state == .idle)
        await model.export(to: file)
        #expect(model.state == .finished(ExportSummary(notes: 3), file))
    }

    @Test func quitting() async throws {
        try await interrupt { model.stopBeforeQuitting() }
        #expect(model.state == .idle)
    }

    @Test func lockingMeanwhile() async throws {
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
        try await mac.flow.account.turnOnLock(password: "password")
        try await interrupt { try mac.flow.account.lockNow() }
        #expect(model.state == .failed(ExportModel.message(for: .closed)))
    }

    @Test func messages() {
        let file = URL(filePath: "/Volumes/Stick/a.zip")
        #expect(ExportModel.message(for: .disk(.noSpace), destination: file).contains("enough free space"))
        #expect(ExportModel.message(for: .disk(.permissionDenied), destination: file).contains("isn’t allowed to save in “Stick”"))
        #expect(ExportModel.message(for: .disk(.ioError), destination: file).contains("couldn’t be written"))
        #expect(ExportModel.message(for: .tooLarge).contains("4 GB"))
    }

    @Test func theSuggestedNameHasTheLocalDate() throws {
        let date = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 0, minute: 5)))
        #expect(ExportModel.suggestedName(on: date) == "Rolltop Export 2026-03-07.zip")
    }
}
