import AppKit
import RolltopCore
import SQLite3
@testable import Rolltop
@testable import RolltopEditor
@testable import RolltopNotes
@testable import RolltopTestSupport
import SwiftUI
import Testing

/// Time limits for what people do most, in the real window with a very big vault.
///
/// Run them with `scripts/test-performance.sh`. The ordinary test run skips them, because the
/// limits are for a release build on a Mac that isn't busy. AGENTS.md says what to do when one
/// fails.
@MainActor
@Suite(.serialized, .enabled(if: SampleVault.cache != nil))
struct PerformanceTests {
    // MARK: The vault

    @Test func openingTheVault() throws {
        let sample = try SampleVault()
        defer { sample.remove() }
        // This one runs in the background.
        var vault: Vault!
        try measure("open the vault, off the main thread", limit: 400, runs: 4) { _ in
            vault = nil
            vault = try Vault.open(path: sample.path, key: SampleVault.key, titles: NoteTitleReader())
        }
        let defaults = try #require(UserDefaults(suiteName: sample.directory.appending(path: "settings").path))
        measure("make the notes model", limit: 20) { _ in _ = NotesModel(vault: vault, defaults: defaults) }
        try measure("read all entries", limit: 12) { _ in _ = try vault.entries() }
        measure("search for a letter", limit: 16) { _ in _ = vault.search(query: "a") }

        // Every title could have been stored with marks by an older version.
        for id in sample.notes {
            let note = try vault.note(id: id)
            _ = try vault.saveNote(id: id, loadedBody: note.body, title: "**\(note.title)**", body: note.body.replacing("# \(note.title)", with: "# **\(note.title)**", maxReplacements: 1))
        }
        try measure("open the vault with 5,000 old titles, off the main thread", limit: 400, runs: 4) { _ in
            vault = nil
            vault = try Vault.open(path: sample.path, key: SampleVault.key, titles: NoteTitleReader())
        }
    }

    /// The vault makes them when it opens, which is off the main thread.
    @Test func previewsOfLetters() {
        let reader = NoteTitleReader()
        for (name, line) in [("1,000 letters", "Dear **Ben**, how are [you](https://example.com)?\n\n"), ("1,000 hostile letters", "[*a](b")] {
            let start = String(repeating: line, count: (name.contains("hostile") ? 7900 : 512) / line.utf8.count)
            measure("previews of \(name) without a title", limit: name.contains("hostile") ? 1500 : 250, runs: 4) { _ in
                for _ in 0..<1000 { _ = reader.preview(start: start) }
            }
        }
    }

    // MARK: The list

    @Test func theList() async throws {
        let app = try await TestApp()
        defer { app.close() }
        let model = app.model, folders = app.sample.folders
        try await app.measure("select a folder", limit: 45) { model.selectSidebar(.folder(folders[$0])) }
        try await app.measure("select all notes", limit: 50, before: { model.selectSidebar(.folder(folders[$0])) }) { _ in
            model.selectSidebar(.allNotes)
        }
        try await app.measure("arrow key in the list", limit: 12, runs: 24) { _ in model.moveSelection(by: 1) }
        try await app.measure("sort the list", limit: 55, runs: 6) { _ in model.sort(by: .title) }
        try await app.measure("type in the search field", limit: 55, before: { _ in model.searchText = "n" }) { _ in
            model.searchText = "no"
        }
        model.searchText = ""
        try await app.measureFrames("scroll the list", limit: 20) { list in
            for i in 0..<40 {
                try await list.step { app.scrollList(to: CGFloat(i) * 300) }
            }
        }
    }

    // MARK: Notes

    @Test func openingNotes() async throws {
        let app = try await TestApp()
        defer { app.close() }
        let model = app.model, notes = app.sample.notes
        try await app.measure("open a note", limit: 90, before: { _ in model.closeNote() }) { model.openNote(notes[$0 * 100]) }
        try await app.measure("go to another note", limit: 65) { model.openNote(notes[$0 * 100 + 1]) }
        try await app.measure("close a note", limit: 65, before: { model.openNote(notes[$0 * 100]) }) { _ in model.closeNote() }
        try await app.measure("create a note", limit: 90, runs: 6, before: { _ in model.closeNote() }) { _ in
            model.createNote(in: nil)
        }
    }

    @Test func writing() async throws {
        let app = try await TestApp()
        defer { app.close() }
        app.model.openNote(app.sample.notes[1])
        try await app.measureWriting("a note", typing: 12, saving: 20)
        try await app.measure("take in synced changes", limit: 45) { _ in app.model.takeInSyncedChanges() }
    }

    // MARK: Windows

    @Test func openingNotesInNewWindows() async throws {
        let app = try await TestApp()
        defer { app.close() }
        let notes = app.sample.notes
        var windows: [KeyWindow] = []
        for (name, note) in [("a note", { notes[$0 * 100] }), ("a very long note", { _ in app.sample.longNote })] as [(String, (Int) -> UUID)] {
            // The window comes in several steps.
            try await app.measure("open \(name) in a new window", limit: 80, lasting: .milliseconds(300), before: { _ in
                windows.popLast().map(app.closeWindow)
            }) { windows.append(try app.openWindow(showing: note($0))) }
            try await app.measure("close the window of \(name)", limit: 50, before: { i in
                if windows.isEmpty, let window = try? app.openWindow(showing: note(i)) { windows.append(window) }
            }) { _ in windows.popLast().map(app.closeWindow) }
        }
    }

    /// The other window shows another note, or the list that the note is in.
    @Test func writingWithTwoWindows() async throws {
        let app = try await TestApp()
        defer { app.close() }
        let note = app.sample.notes[1]
        for (name, other) in [("another note", app.sample.notes[2]), ("the list", nil)] {
            app.model.closeNote()
            if let other { app.model.openNote(other) }
            let window = try app.openWindow(showing: note)
            try await app.measureWriting("a note beside \(name)", typing: 12, saving: 20)
            try await app.measure("go to the other window with \(name)", limit: 50, before: { _ in
                window.comeToFront()
                _ = window.firstResponder.map { ($0 as? MarkdownTextView)?.insertText("x", replacementRange: NSRange(location: 50, length: 0)) }
            }) { _ in app.window.comeToFront() }
            app.closeWindow(window)
        }
    }

    @Test func goingToTheWindowWithANote() async throws {
        let app = try await TestApp()
        defer { app.close() }
        let window = try app.openWindow(showing: app.sample.longNote)
        defer { window.close() }
        try await app.measure("go to the window with a note", limit: 50, before: { _ in app.window.comeToFront() }) { _ in
            app.model.openNote(app.sample.longNote)
        }
        #expect(window.isKeyWindow && app.model.openNoteID == nil)
    }

    @Test func writingInALongNoteWithTwoWindows() async throws {
        let app = try await TestApp()
        defer { app.close() }
        let window = try app.openWindow(showing: app.sample.longNote)
        defer { window.close() }
        try await app.measureWriting("a very long note beside the list", typing: 25, saving: 40)
    }

    @Test func writingInALongNote() async throws {
        let app = try await TestApp()
        defer { app.close() }
        app.model.openNote(app.sample.longNote)
        try await app.measureWriting("a very long note", typing: 25, saving: 40)
        for (place, limit) in [("end", 150.0), ("start", 65.0)] {
            if place == "start" { try app.moveCursor(to: 0) }
            try await app.settle()
            try await app.measure("zoom a very long note, \(place)", limit: limit, runs: 6) {
                app.settings.textSize = 18 + Double($0 % 2)
            }
            let fonts = EditorFont.allCases.filter { $0 != app.settings.font }
            try await app.measure("change its font, \(place)", limit: limit, runs: fonts.count) { app.settings.font = fonts[$0] }
            try await app.measure("change its paragraph spacing, \(place)", limit: limit, runs: 8) {
                app.settings.paragraphSpacing = ParagraphSpacing.allCases[$0 % 4]
            }
            app.settings.paragraphSpacing = .normal
            try await app.measure("turn spelling checks off and on, \(place)", limit: 50, runs: 8) {
                app.settings.checksSpelling = $0 % 2 == 1
            }
        }
    }

    /// What changes more than one character, or what the lines below are.
    @Test func formattingInALongNote() async throws {
        let app = try await TestApp()
        defer { app.close() }
        app.model.openNote(app.sample.longNote)
        try await app.settle()
        let editor = try app.editor()
        for (place, character) in [("start", 50), ("end", editor.string.utf16.count - 10)] {
            try app.moveCursor(to: character)
            try await app.settle()
            try await app.measure("move the cursor, \(place)", limit: 25, runs: 24) { _ in editor.moveLeft(nil) }
            try await app.measure("make a word bold, \(place)", limit: 25) { _ in editor.perform(.bold) }
            try await app.measure("Return, \(place)", limit: 25) { _ in editor.insertNewline(nil) }
            try await app.measure("complete a mark, \(place)", limit: 25, before: { _ in
                for mark in ["\n", "-"] { editor.insertText(mark, replacementRange: editor.selectedRange()) }
            }) { _ in editor.insertText(" ", replacementRange: editor.selectedRange()) }
            // Every line below could become code.
            try await app.measure("type a fence, \(place)", limit: 60, before: { _ in
                for mark in ["\n", "`", "`"] { editor.insertText(mark, replacementRange: editor.selectedRange()) }
            }) { _ in editor.insertText("`", replacementRange: editor.selectedRange()) }
        }
    }

    // MARK: Settings

    @Test func openingSettings() async throws {
        let app = try await TestApp(hasAccount: true)
        defer { app.close() }
        let mac = try #require(app.mac)
        let export = ExportModel(app: mac.app, composers: mac.composers)
        var window: NSWindow?
        // It takes about 54 ms, and the goal is 50. macOS's tab bar causes 24 of them. The
        // Account tab isn't part of it: SwiftUI makes it when it's chosen.
        try await app.measure("open Settings", limit: 90, runs: 8, before: { _ in window?.close() }) { _ in
            let view = SettingsView(settings: app.settings, account: mac.flow, export: export)
            let new = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 460, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
            new.isReleasedWhenClosed = false
            new.contentView = NSHostingView(rootView: view)
            new.orderBack(nil)
            window = new
        }
        window?.close()
    }

    // MARK: In the background

    @Test func exporting() async throws {
        let app = try await TestApp()
        defer { app.close() }
        let vault = app.vault, file = app.sample.directory.appending(path: "export.zip")
        let export = { @Sendable in
            _ = try Exporter.export(vault, unsent: { try unsentLetters(vault: vault) }, to: file)
        }
        var times: [Duration] = []
        for _ in 0..<4 {
            let start = ContinuousClock.now
            try await Task.detached(operation: export).value
            times.append(.now - start)
        }
        check("export everything, off the main thread", typical(times), limit: 3000, #_sourceLocation)

        // The same as without an export, which takes turns with the window at using the vault.
        app.model.openNote(app.sample.notes[1])
        let exports = Task.detached { while !Task.isCancelled { try export() } }
        try await app.measureWriting("a note while exporting", typing: 12, saving: 20)
        app.model.closeNote()
        try await app.measure("arrow key in the list while exporting", limit: 12, runs: 24) { _ in app.model.moveSelection(by: 1) }
        exports.cancel()
        _ = await exports.result
    }

    // MARK: Letters

    /// More drafts than anyone has.
    @Test func drafts() async throws {
        let app = try await TestApp(hasAccount: true)
        defer { app.close() }
        let model = app.model, composer = try #require(app.mac?.composer)
        for i in 0..<500 {
            let title = "Draft \(i)", body = "# \(title)\n\n" + String(repeating: "Dear Ben, it rained again. ", count: 50)
            _ = try app.vault.saveDraft(id: nil, loadedBody: "", title: title, body: body, answers: nil)
        }
        model.mailbox.reloadDrafts()
        try await app.settle()
        try await app.measure("open Drafts", limit: 45, before: { _ in model.selectSidebar(.allNotes) }) { _ in
            model.selectSidebar(.drafts)
        }
        try await app.measure("arrow key in Drafts", limit: 12, runs: 24) { _ in model.mailbox.moveSelection(by: 1) }
        try await app.measure("start a new letter in Drafts", limit: 45, before: { _ in composer.stop() }) { _ in
            composer.start(.blank)
        }
        let ids = model.mailbox.drafts.map(\.id)
        try await app.measure("open a draft", limit: 45, before: { _ in composer.stop() }) { composer.start(.draft(ids[$0 * 10])) }
    }

    /// As many letters as there are notes. `TestVault` gives them to the app in place of the core, which
    /// has them in memory too.
    private static func manyLetters() -> [Letter] {
        (0..<5000).map { i in
            let isSent = i % 5 < 2, title = i % 3 == 0 ? "" : "Letter \(i)"
            return letter(
                title, from: "Person \(i % 300)", in: isSent ? .sent : .inbox, body: "Dear Ada, this is letter \(i). It rained again.",
                isRead: i % 2 == 0, isFirstFromSender: !isSent && i % 10 < 2, date: .now.addingTimeInterval(-3600 * Double(i))
            )
        }
    }

    @Test func aBigMailbox() async throws {
        let app = try await TestApp(hasAccount: true, mail: Self.manyLetters())
        defer { app.close() }
        let model = app.model, mailbox = model.mailbox, vault = try #require(app.madeUp)
        try await app.measure("open the Inbox, 3,000 letters", limit: 45, before: { _ in model.selectSidebar(.allNotes) }) { _ in
            model.selectSidebar(.inbox)
        }
        try await app.measure("arrow key in the Inbox", limit: 12, runs: 24) { _ in mailbox.moveSelection(by: 1) }
        let last = mailbox.rows.count - 1
        mailbox.select(mailbox.rows[last].id)
        try await app.settle()
        // This one scrolls too.
        try await app.measure("arrow key at the end of the Inbox", limit: 20, runs: 24) { _ in mailbox.moveSelection(by: -1) }
        try await app.measure("take in a sync without letters", limit: 16) { _ in mailbox.reload() }
        try await app.measure("take in a new letter", limit: 45, before: { i in
            vault.mail.insert(letter("New \(i)", date: .now), at: 0)
        }) { _ in mailbox.reload() }
        let unread = mailbox.rows.filter(\.isUnread).map(\.id)
        try await app.measure("open an unread letter", limit: 90, before: { _ in mailbox.closeLetter() }) { mailbox.open(unread[$0 * 100]) }
        try await app.measure("close it", limit: 65, before: { mailbox.open(unread[$0 * 100]) }) { _ in mailbox.closeLetter() }
        // Without the question before it, whose panel takes much longer to close.
        mailbox.closeLetter()
        try await app.settle()
        try await app.measure("delete a letter", limit: 45) {
            mailbox.requestDeletion(of: mailbox.rows[$0 * 10])
            mailbox.confirmDeletion()
        }
    }

    @Test func lettersInNewWindows() async throws {
        let app = try await TestApp(hasAccount: true, mail: Self.manyLetters())
        defer { app.close() }
        let model = app.model
        model.selectSidebar(.inbox)
        let unread = model.mailbox.rows.filter(\.isUnread).map(\.id)
        var windows: [KeyWindow] = []
        try await app.measure("open a letter in a new window", limit: 80, lasting: .milliseconds(300), before: { _ in
            windows.popLast().map(app.closeWindow)
        }) { windows.append(try app.openWindow(#require(NotesModel(showingLetter: unread[$0 * 100], in: .inbox, beside: model)))) }
        windows.popLast().map(app.closeWindow)
    }

    @Test func writingALetterInANewWindow() async throws {
        let app = try await TestApp(hasAccount: true)
        defer { app.close() }
        let composers = try #require(app.mac?.composers), model = app.model
        var open: (window: KeyWindow, model: NotesModel)?
        func close() {
            guard let last = open else { return }
            app.closeWindow(last.window)
            app.mac?.app.windowDidClose(last.model)
            open = nil
        }
        func write() throws {
            let id = try #require(composers.startInNewWindow(.blank, from: model))
            let new = try #require(app.mac?.app.notes(inWindow: id))
            open = (try app.openWindow(new), new)
        }
        try await app.measure("start a letter in a new window", limit: 80, lasting: .milliseconds(300), before: { _ in close() }) { _ in
            try write()
        }
        close()
    }

    /// The sidebar's popover reads this on the main thread when it opens, and then in the background.
    @Test func countingWhatIsBackedUp() throws {
        let sample = try SampleVault()
        defer { sample.remove() }
        // As if a server had confirmed everything.
        var database: OpaquePointer?
        #expect(sqlite3_open(sample.path, &database) == SQLITE_OK)
        let confirm = """
            INSERT INTO sync_records (id, server_version, base_version) SELECT id, version, version FROM records;
            INSERT INTO meta (name, value) VALUES ('sync_account', x'01010101010101010101010101010101');
            """
        #expect(sqlite3_exec(database, confirm, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(database)
        let vault = try Vault.open(path: sample.path, key: SampleVault.key)
        defer { vault.close() }
        let account = "AQEBAQEBAQEBAQEBAQEBAQ"
        #expect(try vault.backup(accountId: account) == Backup(notes: 5001, folders: 100, letters: 0, waiting: 0))
        try measure("count what is backed up", limit: 10) { _ in _ = try vault.backup(accountId: account) }
        try measure("count what is backed up, never synced", limit: 10) { _ in _ = try vault.backup(accountId: "") }
    }

    /// Another Mac's changes arrive while the user types, and the text isn't saved yet.
    @Test func syncingWhileWriting() async throws {
        let app = try await TestApp(hasAccount: true, mail: Self.manyLetters())
        defer { app.close() }
        let model = app.model, vault = try #require(app.madeUp)
        model.openNote(app.sample.notes[1])
        try await app.settle()
        let editor = try app.editor()
        try app.moveCursor(to: 50)
        func addNote(_ i: Int) { _ = try? vault.add("# Synced \(i)") }
        func addDraft(_ i: Int) {
            _ = try? app.vault.saveDraft(id: nil, loadedBody: "", title: "Draft \(i)", body: "# Draft \(i)", answers: nil)
        }
        func addLetter(_ i: Int) { vault.mail.insert(letter("New \(i)", date: .now), at: 0) }
        func addContact(_ i: Int) { vault.people.append(Contact(id: UUID(), name: "Person \(i)", isNameConfirmed: true)) }
        let kinds: [(String, VaultChanges, Double, (Int) -> Void)] = [
            ("a note", VaultChanges(notes: true), 45, addNote),
            ("a draft", VaultChanges(drafts: true), 16, addDraft),
            ("a letter", VaultChanges(letters: true), 25, addLetter),
            ("a contact", VaultChanges(contacts: true), 20, addContact),
            ("all of them", .everything, 60, { i in
                addNote(100 + i)
                addDraft(100 + i)
                addLetter(100 + i)
                addContact(100 + i)
            }),
        ]
        for (name, changes, limit, change) in kinds {
            try await app.measure("type while a sync brings \(name)", limit: limit, before: change) { _ in
                editor.insertText("x", replacementRange: editor.selectedRange())
                model.takeInSyncedChanges(changes)
            }
        }
        #expect(model.save())
    }

    @Test func writingLetters() async throws {
        let app = try await TestApp(hasAccount: true)
        defer { app.close() }
        let model = app.model, notes = app.sample.notes
        let composer = try #require(app.mac?.composer)
        func start() { composer.start(.note(model.openNoteID!)) }
        try await app.measure("open a letter from a note", limit: 45, before: {
            composer.stop()
            model.openNote(notes[$0 * 100])
        }) { _ in start() }
        try await app.measure("close a letter", limit: 35, before: { _ in start() }) { _ in composer.leave() }
        try await app.measure("close a changed letter", limit: 35, before: { _ in
            start()
            composer.edit(composer.text + "x", generation: composer.generation)
        }) { _ in composer.leave() }

        for (name, note, typing, saving) in [
            ("a letter", notes[1], 12.0, 20.0), ("a very long letter", app.sample.longNote, 25, 40),
        ] {
            composer.stop()
            model.openNote(note)
            try await app.settle()
            start()
            try await app.settle()
            try app.focusLetter()
            try await app.measureWriting(name, typing: typing, saving: saving) { composer.save() }

            // The text below it must not be laid out again for a letter of the address.
            let address = try app.focusAddress()
            try await app.settle()
            try await app.measure("type in the address of \(name)", limit: 12, runs: 24) { _ in
                address.insertText("x", replacementRange: address.selectedRange())
            }
            // The text moves down here.
            try await app.measure("press Return in the address of \(name)", limit: 25, runs: 6) { _ in
                address.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            }
        }
    }

    /// As many contacts as there are notes, which is more than anyone has.
    @Test func manyContacts() async throws {
        let app = try await TestApp(hasAccount: true, people: (0..<5000).map { i in
            Contact(id: UUID(), name: "Person \(i)", isNameConfirmed: true, address: i % 3 == 0 ? nil : "\(i) Baker Street\nLondon")
        })
        defer { app.close() }
        let composer = try #require(app.mac?.composer)
        #expect(composer.contacts.count == 5000)
        composer.start(.blank)
        try await app.settle()
        let name = try app.focusAddress("Name")
        try await app.measure("type a name that many contacts have", limit: 12, runs: 6) { i in
            name.insertText(Array("person")[i].description, replacementRange: name.selectedRange())
        }
        #expect(composer.suggestions.isOpen)
        try await app.measure("type a name that no contact has", limit: 16, runs: 24) { _ in
            name.insertText("x", replacementRange: name.selectedRange())
        }
        composer.choose(.contact(composer.contacts[1].id))
        try await app.settle()
        let address = try app.focusAddress()
        address.insertText("x", replacementRange: address.selectedRange())
        try await app.settle()
        try await app.measure("type an address with many contacts", limit: 16, runs: 24) { _ in
            address.insertText("x", replacementRange: address.selectedRange())
        }

        try await app.measure("open the address book", limit: 90, runs: 6, before: { _ in
            app.closeSheet()
            app.focusAddressBookButton()
        }) { _ in app.press(" ", 49) }
        #expect(app.hasSheet)
        app.closeSheet()
        // As the sheet does.
        let list = ContactList(composer.contacts)
        try measure("search the address book", limit: 15) { i in list.query = i % 2 == 0 ? "london" : "nobody" }
    }

    /// More letters than anyone has waiting, in the real outbox. Some are long.
    @Test func aFullOutbox() async throws {
        let app = try await TestApp(hasAccount: true, usesRealOutbox: true)
        defer { app.close() }
        let model = app.model, notes = app.sample.notes
        let mac = try #require(app.mac), composer = mac.composer
        let ben = LetterRecipient.person(name: "Ben Jonson", address: "221B Baker Street, London")
        let real = try #require(mac.makeLetters(app.vault, session("token")))
        for i in 0..<300 {
            let text = "# Letter \(i)\n\n" + String(repeating: "Dear Ben, it rained again. ", count: i % 30 == 0 ? 20_000 : 50)
            _ = try real.write(to: ben, title: "Letter \(i)", body: text)
        }
        func settle() async throws {
            try await mac.wait { mac.letters.isIdle }
            try await app.settle()
        }
        mac.letters.macDidWake()
        try await settle()
        #expect(mac.letters.waiting.count == 300)

        try measure("read the outbox, off the main thread", limit: 100) { _ in _ = try real.outbox() }
        // The outbox is read after each of these.
        try await app.measure("exchange letters, 300 waiting", limit: 8) { _ in mac.letters.macDidWake() }
        try await settle()
        try await app.measure("send a letter, 300 waiting", limit: 60, before: {
            model.openNote(notes[$0 * 100])
            composer.start(.note(notes[$0 * 100]))
            (composer.name, composer.address) = ("Ben Jonson", "221B Baker Street, London")
        }) { _ in composer.send() }
        try await settle()
        #expect(mac.letters.waiting.count == 312)
        model.closeNote()
        try await app.measure("open Sent, 300 waiting", limit: 60, before: { _ in model.selectSidebar(.allNotes) }) { _ in
            model.selectSidebar(.sent)
        }
        let ids = mac.letters.waiting.map(\.id)
        try await app.measure("try a letter again, 300 waiting", limit: 15) { mac.letters.retry(ids[$0 + 1]) }
        try await settle()
        // Without the question before it, whose panel takes much longer to close.
        try await app.measure("discard a letter, 300 waiting", limit: 15) { try mac.letters.discard(ids[$0 + 20]) }
        try await settle()
        #expect(mac.letters.waiting.count == 300)

        // The outbox is read all the time, and takes turns with the window at using the vault.
        model.selectSidebar(.allNotes)
        model.openNote(notes[1])
        let reads = Task.detached { while !Task.isCancelled { _ = try real.outbox() } }
        try await app.measureWriting("a note, reading the outbox", typing: 12, saving: 20)
        reads.cancel()
        _ = await reads.result
    }

    /// The copy must be there as fast as the note itself.
    @Test func openingAVeryLongLetter() async throws {
        let app = try await TestApp(hasAccount: true)
        defer { app.close() }
        let model = app.model, note = app.sample.longNote
        let composer = try #require(app.mac?.composer)
        try await app.measure("open a very long note", limit: 150, runs: 6, before: { _ in model.closeNote() }) { _ in
            model.openNote(note)
        }
        try await app.measure("open a very long letter", limit: 140, runs: 6, before: { _ in composer.stop() }) { _ in
            composer.start(.note(note))
        }
    }

    // MARK: Text that someone made slow

    /// One line of a megabyte, as anyone can send it. The first is only long.
    private static let hostileLines = [
        ("prose", "The quick brown fox jumps over the **lazy** dog. "), ("marks", "x* "), ("open links", "[]("),
        ("links", "[a](b)"), ("Arabic", "السلام عليكم "),
    ].map { name, unit in (name: name, text: "# \(name)\n\n" + String(repeating: unit, count: 1_040_000 / unit.utf8.count)) }

    @Test func openingHostileLetters() async throws {
        let app = try await TestApp(hasAccount: true, mail: Self.hostileLines.map { letter($0.name, body: $0.text, isRead: true) })
        defer { app.close() }
        let mailbox = app.model.mailbox
        app.model.selectSidebar(.inbox)
        try await app.settle()
        for line in Self.hostileLines {
            let id = try #require(mailbox.rows.first { $0.title == line.name }?.id)
            try await app.measure("open a letter of 1 MB, \(line.name)", limit: 100, runs: 6, before: { _ in mailbox.closeLetter() }) { _ in
                mailbox.open(id)
            }
            #expect(mailbox.openLetter?.body == line.text)
        }
    }

    /// The same text as a note, and copied into a letter.
    @Test func hostileNotes() async throws {
        let app = try await TestApp(hasAccount: true)
        defer { app.close() }
        let model = app.model
        let composer = try #require(app.mac?.composer)
        for line in Self.hostileLines {
            let note = try app.vault.createNote(parentId: nil, title: line.name, body: line.text).id
            model.takeInSyncedChanges()
            try await app.measure("open a note of 1 MB, \(line.name)", limit: 120, runs: 6, before: { _ in model.closeNote() }) { _ in
                model.openNote(note)
            }
            try await app.measureWriting("1 MB, \(line.name)", typing: 60, saving: 100)
            try await app.measure("a letter from it, \(line.name)", limit: 120, runs: 6, before: { _ in composer.stop() }) { _ in
                composer.start(.note(note))
            }
            composer.stop()
        }
    }

    @Test func homeAndEnd() async throws {
        let app = try await TestApp()
        defer { app.close() }
        for line in Self.hostileLines {
            let note = try app.vault.createNote(parentId: nil, title: line.name, body: line.text).id
            app.model.takeInSyncedChanges()
            app.model.openNote(note)
            try await app.settle()
            let editor = try app.editor()
            try app.moveCursor(to: 500_000)
            try await app.settle()
            for (name, modifiers) in [("Home and End", NSEvent.ModifierFlags.function), ("the same with Shift", [.function, .shift])] {
                let keys = try [("\u{F72B}", 119), ("\u{F729}", 115)].map { key, code in
                    try #require(NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                        characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: UInt16(code)
                    ))
                }
                try await app.measure("\(name) in 1 MB, \(line.name)", limit: 20) { editor.keyDown(with: keys[$0 % 2]) }
            }
            app.model.closeNote()
        }
    }

    // MARK: Printing

    /// The pages of a note, and of 1 MB. The first two steps run off the main thread before the
    /// print panel opens. The others are what an open panel waits for.
    @Test func printing() throws {
        let paper = PrintPaper(size: CGSize(width: 595, height: 842), margins: .init(top: 90, left: 72, bottom: 90, right: 72))
        var narrow = paper
        narrow.margins.left = 100
        let unit = "# Heading\n\nThe quick **brown** fox jumps over the [lazy](https://example.com) dog. It *never* stops, and `runs` on and on until the line is full.\n\n- One\n- Two\n\n```\nlet x = 1\n```\n\n"
        let long = String(repeating: unit, count: 1_040_000 / unit.utf8.count)
        let texts = [("an ordinary note", "# Note\n\n" + String(repeating: unit, count: 10))] + [("long", "# Long\n\n" + long)] + Self.hostileLines.map { ($0.name, $0.text) }
        for (name, text) in texts {
            let printed = PrintedText(title: name, markdown: text, style: .standard)
            var layout: PrintLayout!
            measure("read to print, \(name)", limit: 800, runs: 3) { _ in layout = PrintLayout(printed) }
            measure("lines to print, \(name)", limit: 1500, runs: 4) { layout.prepare(for: $0 % 2 == 0 ? paper : narrow) }
            var pages = layout.pages(on: narrow, options: PrintOptions())
            measure("change a print option, \(name)", limit: 25) {
                pages = layout.pages(on: narrow, options: PrintOptions(title: $0 % 2 == 0 ? .header : .off))
            }
            let context = CGContext(consumer: CGDataConsumer(data: NSMutableData())!, mediaBox: nil, nil)!
            measure("draw \(pages.count) pages, \(name)", limit: 6000, runs: 2) { _ in
                for page in 0..<pages.count {
                    context.beginPDFPage(nil)
                    pages.draw(page, in: context)
                    context.endPDFPage()
                }
            }
        }
    }

    // MARK: Moving parts

    @Test func animations() async throws {
        let app = try await TestApp()
        defer { app.close() }
        let sidebar = app.model.sidebar
        for (place, note) in [("list", nil), ("note", app.sample.notes[1])] {
            if let note { app.model.openNote(note) }
            try await app.settle()
            try await app.measureFrames("slide the sidebar, \(place)", limit: 70) { frames in
                for isShown in [false, true] {
                    try await frames.step(lasting: .milliseconds(500)) { sidebar.isShown = isShown }
                }
            }
            try await app.measure("drag the sidebar's edge, \(place)", limit: 45) { sidebar.resize(to: 200 + CGFloat($0 * 4)) }
            try await app.measure("resize the window, \(place)", limit: 45) { app.resize(width: 1000 - CGFloat($0) * 20) }
        }
    }

    /// In a narrow window, the lines get longer when the sidebar hides, and all text wraps anew.
    @Test func hidingTheSidebarNextToALongNote() async throws {
        let app = try await TestApp()
        defer { app.close() }
        let sidebar = app.model.sidebar
        app.model.openNote(app.sample.longNote)
        try await app.settle()
        let editor = try app.editor(), end = editor.string.utf16.count - 10
        for (width, window) in [(1100, "wide"), (760, "narrow")] {
            app.resize(width: CGFloat(width))
            for (place, character) in [("start", 50), ("end", end)] {
                try app.moveCursor(to: character)
                try await app.settle()
                for (name, isShown) in [("hide", false), ("show", true)] {
                    try await app.measure("\(name) the sidebar, \(window), \(place)", limit: 150, runs: 6, before: { _ in
                        sidebar.isShown = !isShown
                    }) { _ in sidebar.isShown = isShown }
                }
                try await app.measureFrames("slide the sidebar, \(window), \(place)", limit: 150) { frames in
                    for isShown in [false, true] {
                        try await frames.step(lasting: .milliseconds(500)) { sidebar.isShown = isShown }
                    }
                }
            }
        }
    }
}

// MARK: Measuring

/// The time that counts for a limit. Other apps can only make an action slower, so this looks
/// at the fastest quarter of the runs.
private func typical(_ times: [Duration]) -> Duration { times.sorted()[times.count / 4] }

private func check(_ name: String, _ time: Duration, limit: Double, _ location: SourceLocation) {
    let milliseconds = time / .milliseconds(1)
    let number = String(format: "%6.1f", milliseconds)
    print("PERF \(name.padding(toLength: 40, withPad: " ", startingAt: 0)) \(number) ms   limit \(Int(limit)) ms")
    #expect(milliseconds <= limit, "\(name) took \(number) ms", sourceLocation: location)
}

/// Checks the time of something that runs without the window.
@MainActor
private func measure(
    _ name: String, limit: Double, runs: Int = 8, location: SourceLocation = #_sourceLocation, _ action: (Int) throws -> Void
) rethrows {
    let times = try (0..<runs).map { run in try ContinuousClock().measure { try action(run) } }
    check(name, typical(times), limit: limit, location)
}

/// The main window with the big vault.
@MainActor
private final class TestApp {
    /// Times each step of a longer movement.
    @MainActor
    final class Frames {
        fileprivate let watch: MainThreadWatch
        fileprivate var times: [Duration] = []
        fileprivate init(_ watch: MainThreadWatch) { self.watch = watch }

        func step(lasting time: Duration = .milliseconds(30), _ action: () throws -> Void) async throws {
            times.append(try await watch.longestStretch(for: time, of: action))
        }
    }

    let sample: SampleVault
    let vault: Vault
    let model: NotesModel
    let settings: AppearanceSettings
    let letters: LetterParts?
    /// Has the account and the letters, if they were asked for.
    let mac: TestMac?
    /// Has the letters, if some were given.
    let madeUp: TestVault?
    let window: KeyWindow
    /// The window that was opened last, or the first one.
    private var front: KeyWindow
    private var frontModel: NotesModel
    private let watch = MainThreadWatch()

    /// `mail` are the letters in the Inbox, which come with notes of their own.
    /// With `usesRealOutbox`, letters wait in the vault for a server that never answers.
    init(hasAccount: Bool = false, mail: [Letter] = [], people: [Contact] = [], usesRealOutbox: Bool = false) async throws {
        sample = try SampleVault()
        let defaults = try #require(UserDefaults(suiteName: sample.directory.appending(path: "settings").path))
        var letters: LetterParts?
        if hasAccount {
            let mac = try TestMac(copying: sample.path, key: SampleVault.key, contents: people.isEmpty ? nil : {
                let vault = TestVault($0)
                vault.people = people
                return vault
            })
            mac.store.session = session("token")
            if usesRealOutbox { mac.makeLetters = { vault, _ in try? OfflineLetters(vault: vault) } }
            letters = LetterParts(letters: mac.letters, composers: mac.composers, account: mac.flow)
            try await mac.flow.account.restore()
            try await mac.wait { mac.letters.isIdle }
            vault = try #require(mac.app.vault)
            if mail.isEmpty {
                madeUp = nil
                model = try #require(mac.app.notes)
            } else {
                let madeUp = TestVault(vault)
                madeUp.mail = mail
                self.madeUp = madeUp
                model = NotesModel(vault: madeUp, defaults: defaults)
            }
            self.mac = mac
        } else {
            vault = try Vault.open(path: sample.path, key: SampleVault.key, titles: NoteTitleReader())
            model = NotesModel(vault: vault, defaults: defaults)
            (mac, madeUp) = (nil, nil)
        }
        settings = AppearanceSettings(defaults: defaults, setAppearance: { _ in })
        self.letters = letters
        window = try await KeyWindow.open(
            MainWindow(model: model, settings: settings, focusMode: FocusMode(), letters: letters), width: 1100, height: 720
        )
        (front, frontModel) = (window, model)
        window.styleMask.insert([.fullSizeContentView, .resizable])
        resize(width: 1100)
        model.selectSidebar(.allNotes)
        try await settle()
    }

    func close() {
        watch.stop()
        window.close()
        sample.remove()
    }

    func settle() async throws {
        for _ in 0..<5 { try await front.settle() }
    }

    /// Opens a note as "Open in New Window" does, apart from what SwiftUI does for its scene.
    func openWindow(showing note: UUID) throws -> KeyWindow {
        try openWindow(#require(NotesModel(showing: note, beside: model)))
    }

    func openWindow(_ new: NotesModel) throws -> KeyWindow {
        front = window.openAnother(
            MainWindow(model: new, settings: settings, focusMode: new.focusMode, letters: letters).background(WindowLink(notes: new) { $0.windowDidClose() }),
            width: 890, height: 720
        )
        frontModel = new
        return front
    }

    func closeWindow(_ other: KeyWindow) {
        #expect(frontModel.save())
        other.close()
        (front, frontModel) = (window, model)
    }

    func resize(width: CGFloat) { window.setContentSize(NSSize(width: width, height: 720)) }

    func scrollList(to y: CGFloat) {
        func scrollViews(in view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        let list = scrollViews(in: window.contentView!).max { $0.documentHeight < $1.documentHeight }!
        list.contentView.scroll(to: NSPoint(x: 0, y: y))
        list.reflectScrolledClipView(list.contentView)
    }

    /// Checks how long an action, and showing its result, holds up the main thread.
    func measure(
        _ name: String, limit: Double, runs: Int = 12, location: SourceLocation = #_sourceLocation,
        lasting time: Duration = .milliseconds(60), before prepare: ((Int) -> Void)? = nil, _ action: (Int) throws -> Void
    ) async throws {
        var times: [Duration] = []
        for run in 0..<runs {
            if let prepare {
                prepare(run)
                try await Task.sleep(for: .milliseconds(60))
            }
            times.append(try await watch.longestStretch(for: time) { try action(run) })
        }
        check(name, typical(times), limit: limit, location)
    }

    /// Checks the longest hold-up during a movement. Goes through it three times.
    func measureFrames(
        _ name: String, limit: Double, location: SourceLocation = #_sourceLocation, _ movement: (Frames) async throws -> Void
    ) async throws {
        var longest: [Duration] = []
        for _ in 0..<3 {
            let frames = Frames(watch)
            try await movement(frames)
            longest.append(frames.times.max()!)
        }
        check(name, longest.min()!, limit: limit, location)
    }

    /// The one with the keyboard focus.
    func editor() throws -> MarkdownTextView { try #require(front.firstResponder as? MarkdownTextView) }

    func moveCursor(to character: Int) throws {
        let editor = try editor()
        editor.setSelectedRange(NSRange(location: character, length: 0))
        editor.scrollRangeToVisible(editor.selectedRange())
    }

    /// Puts the cursor in the letter. The note below it can't be edited.
    func focusLetter() throws {
        func editors(in view: NSView) -> [MarkdownTextView] {
            (view as? MarkdownTextView).map { [$0] } ?? view.subviews.flatMap(editors)
        }
        let letter = editors(in: window.contentView!).first { $0.isEditable }
        window.makeFirstResponder(try #require(letter))
    }

    func press(_ character: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) {
        window.sendEvent(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: character, charactersIgnoringModifiers: character,
            isARepeat: false, keyCode: code
        )!)
    }

    /// Goes back from the name to the button beside it.
    func focusAddressBookButton() {
        _ = try? focusAddress("Name")
        press("\u{19}", 48, .shift)
    }

    var hasSheet: Bool { window.attachedSheet != nil }

    func closeSheet() {
        (window.attachedSheet?.firstResponder as? NSTextView)?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
    }

    /// Puts the cursor in the address above the letter.
    func focusAddress(_ label: String = "Address") throws -> PrivateTextView {
        func fields(in view: NSView) -> [PrivateTextView] { (view as? PrivateTextView).map { [$0] } ?? view.subviews.flatMap(fields) }
        let address = try #require(fields(in: window.contentView!).first { $0.accessibilityLabel() == label })
        window.makeFirstResponder(address)
        return address
    }

    /// Checks what marking misspelled words takes, which happens once typing pauses.
    private func measureSpelling(_ name: String, _ place: String, _ location: SourceLocation, _ type: () -> Void) async throws {
        var times: [Duration] = []
        for _ in 0..<4 {
            type()
            try await Task.sleep(for: .milliseconds(60))
            // Until just before the text is saved.
            times.append(try await watch.longestStretch(for: .milliseconds(380)) {})
        }
        check("mark spelling in \(name), \(place)", typical(times), limit: 25, location)
    }

    /// Checks typing and saving near the start and at the end of the open note or letter.
    func measureWriting(
        _ name: String, typing: Double, saving: Double, location: SourceLocation = #_sourceLocation, save: (() -> Bool)? = nil
    ) async throws {
        try await settle()
        let editor = try editor()
        for (place, character) in [("start", 50), ("end", editor.string.utf16.count - 10)] {
            try moveCursor(to: character)
            try await settle()
            func type() { editor.insertText("x", replacementRange: editor.selectedRange()) }
            try await measure("type in \(name), \(place)", limit: typing, runs: 24, location: location) { _ in type() }
            try await measureSpelling(name, place, location) { type() }
            try await measure("save \(name), \(place)", limit: saving, runs: 8, location: location) { _ in
                type()
                #expect(save?() ?? frontModel.save())
            }
            try await measure("press Return in \(name), \(place)", limit: typing, runs: 12, location: location) { _ in
                editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            }
        }
    }
}

/// The core's letters without a server. Every exchange ends at once, before the core could send
/// anything.
private final class OfflineLetters: LettersProtocol {
    private let letters: Letters

    init(vault: Vault) throws {
        // Nothing listens there, and nothing asks.
        let client = try AccountClient.withServer(url: "http://127.0.0.1:1")
        let text = { (count: Int) in Data(repeating: 1, count: count).base64EncodedString().replacing("=", with: "").replacing("+", with: "-").replacing("/", with: "_") }
        let session = AccountSession(
            name: "Ada", accountId: text(16), identity: text(32), token: text(32), address: "12 Shady Lane, London"
        )
        letters = try Letters(client: client, vault: vault, session: session)
    }

    func exchange(observer: SyncObserver) async -> LettersReport { lettersReport(.Offline(message: "")) }
    func checkAddresses(observer: SyncObserver) async -> UInt32? { nil }
    func turnOn(password: String) async throws {}
    func removeMac(number: UInt8, password: String, observer: SyncObserver) async throws {}
    func write(to: LetterRecipient, title: String, body: String) throws -> UUID { try letters.write(to: to, title: title, body: body) }
    func outbox() throws -> Outbox { try letters.outbox() }
    func outboxBody(id: UUID) throws -> String { try letters.outboxBody(id: id) }
    func discard(id: UUID) throws { try letters.discard(id: id) }
    func retry(id: UUID) throws { try letters.retry(id: id) }
    func keyChanges() throws -> [KeyChange] { try letters.keyChanges() }
    func acceptKey(change: KeyChange) throws { try letters.acceptKey(change: change) }
    func macs() throws -> [MacWithLetters] { try letters.macs() }
}

private extension NSScrollView {
    var documentHeight: CGFloat { documentView?.frame.height ?? 0 }
}
