import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Synchronization
import System
import Testing

/// Exports real vaults, and unpacks the files with the tools of macOS.
@Suite struct ExporterTests {
    private let directory: TemporaryDirectory
    private let vault: TestVault
    private let now = Date(timeIntervalSince1970: 1_798_455_845) // 2026-12-28 11:04:05 UTC
    private let root = "Rolltop Export 2026-12-28"
    private var file: URL { directory.url.appending(path: "export.zip") }

    init() throws {
        directory = try TemporaryDirectory()
        vault = TestVault(try Vault.open(path: directory.url.appending(path: "v.sqlite").path, key: Data(repeating: 1, count: 32)))
    }

    @discardableResult
    private func export(
        unsent: [UnsentLetter] = [], by partial: PartialFile = PartialFile(), report: @escaping (Exporter.Progress) -> Void = { _ in }
    ) throws -> ExportSummary {
        try Exporter.export(
            vault, unsent: { unsent }, to: file, by: partial, now: now, timeZone: .gmt, locale: Locale(identifier: "en_GB"),
            report: report
        )
    }

    @discardableResult
    private func run(_ tool: String, _ arguments: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: tool)
        process.arguments = arguments
        process.environment = ["LC_ALL": "en_US.UTF-8", "TZ": "UTC"]
        let output = Pipe()
        (process.standardOutput, process.standardError) = (output, output)
        try process.run()
        let text = String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(tool) says: \(text.suffix(2000))")
        return text
    }

    /// Checks the file with `unzip -t`, and unpacks it with ditto, as Finder does.
    private func unpack() throws -> URL {
        #expect(try run("/usr/bin/unzip", "-t", file.path).contains("No errors detected"))
        let folder = directory.url.appending(path: UUID().uuidString)
        try run("/usr/bin/ditto", "-x", "-k", file.path, folder.path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [root])
        return folder.appending(path: root)
    }

    /// Everything in a folder, with "/" behind the folders. Accents are never apart.
    private func paths(in folder: URL) throws -> Set<String> {
        let paths = try FileManager.default.subpathsOfDirectory(atPath: folder.path)
        return Set(paths.map { path in
            var isFolder: ObjCBool = false
            FileManager.default.fileExists(atPath: folder.appending(path: path).path, isDirectory: &isFolder)
            return path.precomposedStringWithCanonicalMapping + (isFolder.boolValue ? "/" : "")
        })
    }

    private func text(_ path: String, in folder: URL) throws -> String {
        String(decoding: try Data(contentsOf: folder.appending(path: path)), as: UTF8.self)
    }

    // MARK: Notes

    @Test func notesInTheirFoldersExactlyAsStored() throws {
        let bodies = [
            "# Été 日本語 👩‍👩‍👧\n\nLine\r\nwith e\u{301}\u{0}and more\n\n", "no heading", "", String(repeating: "All work. ", count: 50_000),
        ]
        let trips = try vault.addFolder("Trips: 2026/27")
        let deep = try vault.addFolder("Süd", in: trips)
        _ = try vault.addFolder("Empty", in: deep)
        _ = try vault.add(bodies[0], in: deep)
        _ = try vault.add(bodies[1], in: trips)
        _ = try vault.add(bodies[2])
        _ = try vault.add(bodies[3])
        #expect(try export() == ExportSummary(notes: 4))

        let folder = try unpack()
        let long = "\(ExportNames.safeName(bodies[3])).md"
        #expect(try paths(in: folder) == [
            "Notes/", "Notes/New Note.md", "Notes/\(long)", "Notes/Trips- 2026-27/", "Notes/Trips- 2026-27/no heading.md",
            "Notes/Trips- 2026-27/Süd/", "Notes/Trips- 2026-27/Süd/Empty/", "Notes/Trips- 2026-27/Süd/Été 日本語 👩‍👩‍👧.md",
        ])
        let files = ["Trips- 2026-27/Süd/Été 日本語 👩‍👩‍👧", "Trips- 2026-27/no heading", "New Note"].map { "Notes/\($0).md" }
        for (file, body) in zip(files + ["Notes/\(long)"], bodies) {
            #expect(try Data(contentsOf: folder.appending(path: file)) == Data(body.utf8))
        }
        let unzipped = directory.url.appending(path: "unzipped")
        try run("/usr/bin/unzip", "-q", file.path, "-d", unzipped.path)
        #expect(try paths(in: unzipped.appending(path: root)) == paths(in: folder))
    }

    @Test func emptyVault() throws {
        #expect(try export() == ExportSummary())
        #expect(try paths(in: unpack()) == ["Notes/"])
    }

    @Test func datesOfNotes() throws {
        let note = try vault.add("Dated")
        let edited = Date(timeIntervalSince1970: 1_700_000_001)
        vault.dates[note] = (created: Date(timeIntervalSince1970: 1_600_000_000), edited: edited)
        let old = try vault.add("Undated")
        vault.dates[old] = (created: nil, edited: nil)
        let ancient = try vault.add("Ancient")
        vault.dates[ancient] = (created: Date(timeIntervalSince1970: -1e12), edited: Date(timeIntervalSince1970: -1e12))
        try export()
        let folder = try unpack().appending(path: "Notes")
        func modified(_ name: String) throws -> Date? {
            try FileManager.default.attributesOfItem(atPath: folder.appending(path: name).path)[.modificationDate] as? Date
        }
        #expect(try modified("Dated.md") == edited)
        #expect(try modified("Undated.md") == now)
        // The creation date is in the file too, whether or not a program uses it.
        let created = withUnsafeBytes(of: UInt32(1_600_000_000).littleEndian) { Data($0) }
        #expect(try Data(contentsOf: file).range(of: created) != nil)
    }

    @Test func hostileTitlesStayInTheFolder() throws {
        let folder = try vault.vault.createFolder(parentId: nil, title: "..").id
        for title in ["../../../evil", "/etc/evil", "..\\evil", ".", "..", "a/../../b", "CON", "x\u{0}y"] {
            _ = try vault.vault.createNote(parentId: folder, title: title, body: title)
        }
        #expect(try export().notes == 8)
        let list = try run("/usr/bin/unzip", "-Z1", file.path).split(separator: "\n")
        #expect(list.count == 11)
        #expect(list.allSatisfy { $0.hasPrefix("\(root)/") && !$0.contains("/../") && !$0.contains("/./") && !$0.contains("\\") })
        #expect(try paths(in: unpack()).count == 10)
    }

    @Test func theSameNamesInTheSameOrderEachTime() throws {
        for title in ["b", "Same", "same", "SAME", "é", "e\u{301}", "a"] {
            for body in ["1", "2"] { _ = try vault.vault.createNote(parentId: nil, title: title, body: title + body) }
            _ = try vault.addFolder(title)
        }
        try export()
        let first = try Data(contentsOf: file)
        try export()
        #expect(try Data(contentsOf: file) == first)
        #expect(try paths(in: unpack()).count == 22)
        // Another note moves nothing.
        let before = try run("/usr/bin/unzip", "-Z1", file.path)
        _ = try vault.vault.createNote(parentId: nil, title: "Same", body: "newest")
        try export()
        let after = try run("/usr/bin/unzip", "-Z1", file.path)
        #expect(Set(after.split(separator: "\n")).subtracting(before.split(separator: "\n")).count == 1)
    }

    @Test func veryDeepFoldersCanBeUnpacked() throws {
        var parent: UUID?
        for level in 0..<40 { parent = try vault.addFolder("\(level) " + String(repeating: "deep ", count: 20), in: parent) }
        _ = try vault.add("At the bottom", in: parent)
        #expect(try export().notes == 1)
        #expect(try paths(in: unpack()).count == 42)
    }

    @Test func moreFilesThanTheOldFormatCounts() throws {
        let file = try FileDescriptor.open(self.file.path, .writeOnly, options: .create, permissions: .ownerReadWrite)
        try file.closeAfter {
            var zip = ZipWriter(to: file, timeZone: .gmt)
            for number in 0..<66_000 { try zip.addFile("\(number)", contents: Data(), modified: now) }
            try zip.finish()
        }
        #expect(try run("/usr/bin/unzip", "-tqq", self.file.path) == "")
        #expect(try run("/usr/bin/unzip", "-Z1", self.file.path).split(separator: "\n").count == 66_000)
    }

    // MARK: Letters

    @Test func letters() throws {
        let date = Date(timeIntervalSince1970: 1_796_306_700) // 2026-12-03 14:05 UTC
        vault.mail = [
            letter("Hello", body: "# Hello\n\nDear Ada", date: date),
            letter("Hello", from: "Eve\n- Date: never", isNameConfirmed: false, fromRemovedMac: true, date: date + 60),
            letter("Answer", in: .sent, body: "Dear Ben", date: date),
            letter("", from: "", in: .sent, body: "Dear Cleo", date: date),
        ]
        let summary = try export(unsent: [
            UnsentLetter(recipientName: "Ben", title: "Answer", body: "Later", writtenAt: date, mayBeSent: false),
            UnsentLetter(recipientName: "Ben", title: "Lost", body: "Perhaps", writtenAt: date, mayBeSent: true),
        ])
        #expect(summary == ExportSummary(letters: 6))
        let folder = try unpack()
        #expect(try paths(in: folder) == [
            "Notes/", "Inbox/", "Inbox/Hello.md", "Inbox/Hello 2.md", "Sent/", "Sent/Answer.md", "Sent/Letter without a title.md",
            "Sent/Answer (not sent).md", "Sent/Lost (not sent).md",
        ])
        #expect(try text("Inbox/Hello.md", in: folder) == "- From: Ben\n- Date: 3 December 2026 at 14:05 GMT\n\n---\n\n# Hello\n\nDear Ada")
        let forged = try text("Inbox/Hello 2.md", in: folder)
        #expect(forged.hasPrefix("- From: Eve - Date: never (what they call themselves)\n- Date: 3 December 2026 at 14:06 GMT\n- This was sent from a Mac"))
        #expect(try text("Sent/Answer.md", in: folder) == "- To: Ben\n- Date: 3 December 2026 at 14:05 GMT\n\n---\n\nDear Ben")
        #expect(try text("Sent/Letter without a title.md", in: folder)
            == "- To: Someone without a name\n- Date: 3 December 2026 at 14:05 GMT\n\n---\n\nDear Cleo")
        #expect(try text("Sent/Answer (not sent).md", in: folder) == "- To: Ben\n- Written: 3 December 2026 at 14:05 GMT\n- Not sent yet\n\n---\n\nLater")
        #expect(try text("Sent/Lost (not sent).md", in: folder).contains("It may have arrived already."))
        // Reading them for this doesn't count as reading.
        #expect(try vault.unreadLetters() == 2)
    }

    @Test func drafts() throws {
        let answer = LetterAnswer(letter: UUID(), contact: nil, name: "Ben", accountId: "AAAAAAAAAAAAAAAAAAAAAA")
        _ = try vault.vault.saveDraft(id: nil, loadedBody: "", title: "Re: Hello", body: "# Re: Hello", answers: answer)
        let moved = try vault.vault.saveDraft(id: nil, loadedBody: "", title: "", body: "Ben", answers: nil).draft.entry.id
        #expect(try export() == ExportSummary(letters: 2))
        var folder = try unpack()
        #expect(try paths(in: folder) == ["Notes/", "Drafts/", "Drafts/Letter without a title.md", "Drafts/Re- Hello.md"])
        let text = try text("Drafts/Re- Hello.md", in: folder)
        #expect(text.hasPrefix("- To: Ben\n- Written: ") && text.hasSuffix("- Not sent yet\n\n---\n\n# Re: Hello"))

        // One that is moved to the desk after the notes were written isn't missing.
        vault.onDraft = { [vault] id in
            if id == moved { _ = try! vault.vault.moveDraft(id: id, parentId: nil, loadedBody: "Ben", title: "Moved", body: "Ben") }
        }
        #expect(try export() == ExportSummary(notes: 1, letters: 1))
        folder = try unpack()
        #expect(try paths(in: folder).contains("Notes/Moved.md"))
    }

    // MARK: A vault that changes meanwhile

    @Test func changesDuringTheExport() throws {
        let doomed = try vault.add("a deleted")
        let kept = try vault.add("b kept")
        let copied = Mutex(false)
        vault.onNote = { [vault] id in
            guard id == kept, !copied.withLock({ let was = $0; $0 = true; return was }) else { return }
            let folder = try! vault.addFolder("New folder")
            _ = try! vault.add("A conflict copy", in: folder)
        }
        vault.noteErrors[doomed] = VaultError.NotFound(id: doomed)
        #expect(try export() == ExportSummary(notes: 2))
        #expect(try paths(in: unpack()) == ["Notes/", "Notes/b kept.md", "Notes/New folder/", "Notes/New folder/A conflict copy.md"])
    }

    @Test func damagedNotesAreCounted() throws {
        let damaged = try vault.add("damaged")
        _ = try vault.add("fine")
        vault.noteErrors[damaged] = VaultError.Tampered(id: damaged)
        #expect(try export() == ExportSummary(notes: 1, unreadable: 1))
    }

    // MARK: Failures

    /// What the private folders of exports look like, so that none is left behind.
    private func expectNothingNew(_ old: String?, _ body: () throws -> Void) throws {
        if let old { try Data(old.utf8).write(to: file) }
        let before = try FileManager.default.contentsOfDirectory(atPath: directory.url.path)
        try body()
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path) == before)
        #expect((try? String(contentsOf: file, encoding: .utf8)) == old)
    }

    private func expectGone(_ folder: URL?) throws {
        let folder = try #require(folder)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test(arguments: [nil, "An older export"]) func aFailureKeepsTheOldFile(old: String?) throws {
        _ = try vault.add("a")
        let bad = try vault.add("b")
        for (error, failure) in [
            (VaultError.Closed, ExportFailure.closed),
            (VaultError.Storage(message: "x"), .vault(.Storage(message: "x"))),
        ] {
            vault.noteErrors[bad] = error
            try expectNothingNew(old) {
                let partial = PartialFile()
                var folder: URL?
                vault.onNote = { _ in folder = folder ?? partial.folder }
                #expect(throws: failure) { try export(by: partial) }
                try expectGone(folder)
            }
        }
    }

    @Test func aCompleteExportReplacesTheOldFile() throws {
        try Data("An older export".utf8).write(to: file)
        let partial = PartialFile()
        var folder: URL?
        var mode: Any?
        vault.onNote = { [file] _ in
            folder = partial.folder
            #expect((try? String(contentsOf: file, encoding: .utf8)) == "An older export")
        }
        _ = try vault.add("a")
        try export(by: partial)
        mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions]
        #expect(mode as? Int == 0o600)
        try expectGone(folder)
        _ = try unpack()
    }

    /// Until it is complete, only the user can open it, and it isn't where the user will look.
    @Test func theUnfinishedFileIsPrivate() throws {
        _ = try vault.add("a")
        let partial = PartialFile()
        var checked = false
        vault.onNote = { [file, directory] _ in
            guard let folder = partial.folder else { return }
            func attribute(_ key: FileAttributeKey, of url: URL) -> Int? {
                (try? FileManager.default.attributesOfItem(atPath: url.path))?[key] as? Int
            }
            #expect(attribute(.posixPermissions, of: folder) == 0o700)
            #expect(attribute(.posixPermissions, of: folder.appending(path: "export.zip")) == 0o600)
            #expect(attribute(.systemNumber, of: folder) == attribute(.systemNumber, of: directory.url))
            #expect((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == ["export.zip"])
            #expect(!folder.path.hasPrefix(directory.url.path))
            #expect(!FileManager.default.fileExists(atPath: file.path))
            checked = true
        }
        try export(by: partial)
        #expect(checked)
    }

    /// The last step can fail too, here because a folder has the name.
    @Test func aFileThatCantTakeItsPlace() throws {
        _ = try vault.add("a")
        let inside = file.appending(path: "kept")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        try Data("kept".utf8).write(to: inside)
        let partial = PartialFile()
        var folder: URL?
        vault.onNote = { _ in folder = partial.folder }
        #expect(throws: ExportFailure.disk(.isDirectory)) { try export(by: partial) }
        try expectGone(folder)
        #expect(try String(contentsOf: inside, encoding: .utf8) == "kept")
    }

    @Test func placesThatCantBeWritten() throws {
        _ = try vault.add("a")
        let folder = directory.url.appending(path: "locked")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        #expect(throws: ExportFailure.disk(.permissionDenied)) {
            try Exporter.export(vault, unsent: { [] }, to: folder.appending(path: "a.zip"))
        }
        #expect(throws: ExportFailure.self) {
            try Exporter.export(vault, unsent: { [] }, to: directory.url.appending(path: "gone/a.zip"))
        }
    }

    @Test func cancelling() async throws {
        for index in 0..<5 { _ = try vault.add("\(index)") }
        try Data("old".utf8).write(to: file)
        let read = Mutex(0)
        vault.onNote = { _ in
            read.withLock { $0 += 1 }
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let task = Task { [vault, file] in try Exporter.export(vault, unsent: { [] }, to: file) }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(read.withLock { $0 } == 1)
        #expect(try String(contentsOf: file, encoding: .utf8) == "old")
    }

    /// As when the app quits: nobody waits for the export.
    @Test func discardingTheFileUnderTheExport() throws {
        for index in 0..<5 { _ = try vault.add("\(index)") }
        let partial = PartialFile()
        var folder: URL?
        vault.onNote = { _ in
            folder = folder ?? partial.folder
            partial.discard()
        }
        #expect(throws: CancellationError.self) { try export(by: partial) }
        try expectGone(folder)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func progress() throws {
        for index in 0..<250 { _ = try vault.add("\(index)") }
        var reports: [Exporter.Progress] = []
        try export { reports.append($0) }
        #expect(reports.first == Exporter.Progress(done: 0, total: 250))
        #expect(reports.last == Exporter.Progress(done: 250, total: 250))
        #expect(reports.count <= 130)
    }
}
