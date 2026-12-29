import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

/// What Print… takes from the main window.
@MainActor
@Suite struct PrintableTextTests {
    private let mac: TestMac
    private let vault: TestVault
    private let notes: NotesModel

    init() throws {
        mac = try TestMac()
        vault = TestVault(try #require(mac.app.vault))
        vault.mail = [
            letter("Hello", from: "Ben"), letter("Odd", from: "Cleo\nTo: Eve", isNameConfirmed: false, fromRemovedMac: true),
            letter("Back", from: "Ben", in: .sent), letter("", from: "", body: "Dear *Ada*"),
        ]
        notes = NotesModel(vault: vault, defaults: mac.defaults)
    }

    private func text(ownName: String? = "Ada") -> PrintableText? {
        PrintableText(openIn: notes, composer: mac.composer, ownName: ownName) { _ in "today" }
    }

    private func open(_ title: String, in mailbox: SidebarItem) throws {
        notes.selectSidebar(mailbox)
        notes.mailbox.open(try #require(notes.mailbox.rows.first { $0.title == title }?.id))
    }

    @Test func nothingIsOpen() {
        #expect(text() == nil)
        #expect(!PrintableText.isAvailable(in: nil, composer: mac.composer))
        notes.selectSidebar(.inbox)
        #expect(text() == nil)
    }

    @Test func aNote() throws {
        let id = try vault.add("Without a *mark*\n\nText")
        notes.takeInSyncedChanges()
        notes.openNote(id)
        #expect(text()?.title == "Without a mark")
        #expect(text()?.body == "Without a *mark*\n\nText" && text()?.facts == [])
        #expect(text()?.hasTitle == true)
        notes.edit(id, text: "# \n\nText")
        #expect(text()?.title == "" && text()?.body == "# \n\nText")
        #expect(text()?.name == ExportNames.safeName(displayTitle("")))
    }

    @Test func letters() throws {
        try open("Hello", in: .inbox)
        #expect(text()?.facts == ["From: Ben", "To: Ada", "Date: today"])
        #expect(text(ownName: nil)?.facts == ["From: Ben", "Date: today"])
        #expect(text()?.name == "Hello" && text()?.body == "# Hello\n\nText")
        // A name can't make up a fact.
        try open("Odd", in: .inbox)
        #expect(text()?.facts.prefix(3) == ["From: Cleo To: Eve (what they call themselves)", "To: Ada", "Date: today"])
        #expect(text()?.facts.last?.contains("has since removed") == true)
        try open("", in: .inbox)
        #expect(text()?.facts.first == "From: Someone without a name" && text()?.name == "Letter without a title")
        #expect(text()?.title == "" && text()?.body == "Dear *Ada*" && text()?.hasTitle == false)
        try open("Back", in: .sent)
        #expect(text()?.facts == ["From: Ada", "To: Ben", "Date: today"])
    }

    @Test func aLetterThatWaits() throws {
        let waiting = waitingLetter("Later", to: "Ben")
        notes.mailbox.readWaiting = { _ in "# Later\n\nText" }
        notes.mailbox.waiting = { [waiting] }
        try open("Later", in: .sent)
        #expect(text()?.facts == ["From: Ada", "To: Ben", "Written: today", "Not sent yet"])
    }
}
