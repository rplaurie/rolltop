import AppKit
@testable import Rolltop
import RolltopCore
@testable import RolltopEditor
@testable import RolltopNotes
@testable import RolltopTestSupport
import SwiftUI
import Testing

/// The first window and another one, off the screen.
@MainActor
@Suite(.serialized) struct FurtherWindowTests {
    private let mac: TestMac
    private let settingsDomain = SettingsDomain()
    private let settings: AppearanceSettings
    private let parts: LetterParts
    private let printer: Printer
    private let hello = letter("Hello")

    init() async throws {
        mac = try TestMac()
        mac.app.contents = { [hello] in
            let vault = TestVault($0)
            vault.mail = [hello]
            return vault
        }
        settings = AppearanceSettings(defaults: settingsDomain.defaults, setAppearance: { _ in })
        parts = LetterParts(letters: mac.letters, composers: mac.composers, account: mac.flow)
        printer = Printer(app: mac.app, composers: mac.composers, account: mac.flow.account, appearance: settings)
        try mac.write("# Secret plan\n\nFirst words")
        try mac.write("# Another\n\nOther words")
        try await mac.flow.account.signIn(name: "Ada", address: "12 St James’s Square", password: "password")
    }

    private func first() throws -> NotesModel { try #require(mac.app.notes) }

    private func openFirst() async throws -> KeyWindow {
        let root = RootView(
            app: mac.app, settings: settings, syncStatus: SyncStatusView(sync: mac.sync, account: mac.flow), account: mac.flow,
            letters: parts, printer: printer
        )
        return try await KeyWindow.open(root, width: 1100, height: 600)
    }

    private func openAnother(_ title: String, from window: KeyWindow) async throws -> (KeyWindow, NotesModel) {
        let note = try #require(first().notes.first { $0.title == title }).id
        return try await show(#require(mac.app.addWindow(showing: note, from: first())), from: window)
    }

    private func show(_ id: UUID, from window: KeyWindow) async throws -> (KeyWindow, NotesModel) {
        let view = FurtherWindow(
            id: id, app: mac.app, settings: settings, syncStatus: SyncStatusView(sync: mac.sync, account: mac.flow),
            letters: parts, printer: printer
        )
        let new = window.openAnother(view, width: 890, height: 600)
        try await new.settle()
        return (new, try #require(mac.app.notes(inWindow: id)))
    }

    private func views<View: NSView>(_ type: View.Type, in window: NSWindow) -> [View] {
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return all(window.contentView!).compactMap { $0 as? View }
    }

    private func editors(in window: NSWindow) -> [MarkdownTextView] { views(MarkdownTextView.self, in: window) }

    @Test func itShowsTheNoteWithTheKeyboardInIt() async throws {
        let window = try await openFirst()
        defer { window.close() }
        let (new, model) = try await openAnother("Secret plan", from: window)
        defer { new.close() }
        let editor = try #require(new.firstResponder as? MarkdownTextView)
        #expect(editor.string == "Secret plan\n\nFirst words")
        #expect(mac.app.frontNotes === model && model.window === new)
        // The text is where it would be without a sidebar.
        #expect(!model.sidebar.isShown)
        #expect(try first().sidebar.isShown)
        let column = editor.convert(editor.bounds, to: nil)
        #expect(abs(column.midX - 445) < 10)
        // macOS keeps the titles of windows, and would open this one again at the next launch.
        #expect(!new.isRestorable && new.title == "Rolltop 2")

        window.comeToFront()
        #expect(try mac.app.frontNotes === first())
    }

    @Test func aNoteThatIsOpenComesToTheFront() async throws {
        let window = try await openFirst()
        defer { window.close() }
        let (new, model) = try await openAnother("Secret plan", from: window)
        defer { new.close() }
        let note = try #require(model.openNoteID), editor = try #require(new.firstResponder as? MarkdownTextView)
        new.makeFirstResponder(nil)
        // As "Open in New Window" does.
        window.comeToFront()
        #expect(try mac.app.addWindow(showing: note, from: first()) == nil)
        #expect(new.isKeyWindow && new.firstResponder === editor)
        // And Return in the list.
        window.comeToFront()
        try first().selectNote(note)
        try await window.settle()
        try await window.press(.return)
        #expect(new.isKeyWindow && !window.isKeyWindow)
        #expect(editors(in: window).isEmpty && mac.app.allWindows.count == 2)
    }

    @Test func aLetterMakesRoomForTheNote() async throws {
        let window = try await openFirst()
        defer { window.close() }
        let note = try #require(first().notes.first { $0.title == "Another" }).id
        try first().openNote(note)
        let (new, model) = try await openAnother("Secret plan", from: window)
        defer { new.close() }
        mac.composer.start(.blank)
        mac.composer.edit("# Letter\n\nDear Ben", generation: mac.composer.generation)
        try await window.settle()
        model.openNote(note)
        for _ in 0..<3 { try await window.settle() }
        #expect(window.isKeyWindow && mac.composer.source == nil)
        #expect((window.firstResponder as? MarkdownTextView)?.string.contains("Other words") == true)
        // It is kept.
        #expect(try mac.app.vault?.drafts().count == 1)
    }

    /// The window comes before most of what it has.
    @Test func allItsButtonsFollow() async throws {
        let window = try await openFirst()
        defer { window.close() }
        let (new, model) = try await openAnother("Secret plan", from: window)
        defer { new.close() }
        try first().openNote(try #require(first().notes.first { $0.title == "Another" }).id)
        func labels(_ window: NSWindow) -> [String] { window.toolbar?.items.map(\.label) ?? [] }
        let buttons = [
            "Close Note", "Text Style", "Bold", "Italic", "Underline", "Link", "Bulleted List", "Numbered List",
            "Reply", "Delete Letter", "", "Send…", "Enter Focus Mode", "New Note",
        ]
        for _ in 0..<5 { try await new.settle() }
        #expect(labels(window) == ["Hide Sidebar"] + buttons)
        #expect(labels(new) == ["Show Sidebar"] + buttons)

        // The list was made under the note.
        model.closeNote()
        try await new.settle()
        #expect(new.firstResponder !== new && !(new.firstResponder is MarkdownTextView))
        #expect(editors(in: new).isEmpty)
    }

    /// It's made only when it shows for the first time.
    @Test func theSidebarOpensForWhatIsInIt() async throws {
        let window = try await openFirst()
        defer { window.close() }
        func field(in window: NSWindow) -> String? { (window.firstResponder as? NSTextView).map { $0.isFieldEditor ? $0.string : "no field" } }

        let (searching, model) = try await openAnother("Secret plan", from: window)
        model.focusSearch()
        try await mac.wait { field(in: searching) == "" }
        #expect(model.sidebar.isShown && model.focusedPane == .search)
        searching.close()

        let (naming, other) = try await openAnother("Secret plan", from: window)
        defer { naming.close() }
        other.createFolder(in: nil)
        let folder = try #require(other.renamingID)
        try await mac.wait { field(in: naming).map { $0 != "no field" && !$0.isEmpty } == true }
        #expect(other.sidebar.isShown && other.renamingID == folder)
    }

    @Test func lockingLeavesNoTextAndClosesIt() async throws {
        try await mac.flow.account.turnOnLock(password: "password")
        let window = try await openFirst()
        defer { window.close() }
        let (new, model) = try await openAnother("Secret plan", from: window)
        defer { new.close() }
        let editor = try #require(new.firstResponder as? MarkdownTextView)
        editor.insertText("My ", replacementRange: NSRange(location: 0, length: 0))
        try mac.flow.account.lockNow()
        try await mac.wait { !new.isVisible }
        try await new.settle()
        #expect(editors(in: new).isEmpty && editors(in: window).isEmpty)
        #expect(views(NSSecureTextField.self, in: window).count == 1)
        #expect(model.window === new)
        #expect(await mac.unlock(password: "password") == nil)
        #expect(mac.app.allWindows.count == 1)
        #expect(try first().notes.contains { $0.title == "My Secret plan" })
    }

    @Test func closingItSavesAndForgetsIt() async throws {
        let window = try await openFirst()
        defer { window.close() }
        let (new, model) = try await openAnother("Secret plan", from: window)
        let note = try #require(model.openNoteID)
        let editor = try #require(new.firstResponder as? MarkdownTextView)
        editor.insertText("My ", replacementRange: NSRange(location: 0, length: 0))
        #expect(new.delegate?.windowShouldClose?(new) == true)
        #expect(try mac.app.vault?.note(id: note).body == "# My Secret plan\n\nFirst words")
        new.close()
        try await new.settle()
        #expect(editors(in: new).isEmpty)
        #expect(mac.app.otherWindows.isEmpty)
        #expect(try mac.app.frontNotes === first())
    }

    /// SwiftUI keeps the first window when it closes, and shows it again later.
    @Test func theFirstWindowShowsNothingWhileItIsClosed() async throws {
        let window = try await openFirst()
        defer { window.close() }
        let note = try #require(first().notes.first).id
        try first().openNote(note)
        try await window.settle()
        let (new, model) = try await openAnother("Secret plan", from: window)
        defer { new.close() }
        #expect(editors(in: window).count == 1)
        window.orderOut(nil)
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        try await window.settle()
        #expect(editors(in: window).isEmpty)
        #expect(mac.app.frontNotes === model && model.isFirstOnScreen)
        #expect(try first().openNoteID == nil)
        model.openNote(note)
        #expect(model.openNoteID == note)

        // It comes back with its list.
        window.orderBack(nil)
        try await window.settle()
        #expect(editors(in: window).isEmpty)
        #expect(try first().isFirstOnScreen)
    }

    @Test func aLetterFromANoteIsInItsWindow() async throws {
        let window = try await openFirst()
        defer { window.close() }
        let (new, model) = try await openAnother("Secret plan", from: window)
        defer { new.close() }
        mac.composers.start(.note(try #require(model.openNoteID)), in: model)
        for _ in 0..<3 { try await new.settle() }
        #expect(editors(in: new).contains { $0.isEditable && $0.string.contains("First words") })
        #expect(editors(in: window).isEmpty)
        #expect(new.firstResponder !== new && new.firstResponder is NSTextView)
        // It closes before the window does, and stays as a draft.
        let composer = mac.composers.composer(in: model)
        composer.edit("Dear Ben", generation: composer.generation)
        #expect(new.delegate?.windowShouldClose?(new) == true)
        #expect(try mac.app.vault?.drafts().count == 1)
    }

    @Test func aLetterToReadAndItsAnswer() async throws {
        let window = try await openFirst()
        defer { window.close() }
        try first().selectSidebar(.inbox)
        let id = try #require(mac.app.addWindow(showingLetter: hello.entry.id, from: first()))
        let (reading, model) = try await show(id, from: window)
        defer { reading.close() }
        for _ in 0..<5 { try await reading.settle() }
        let text = try #require(editors(in: reading).first)
        #expect(text.string == "Hello\n\nText" && !text.isEditable && reading.firstResponder === text)

        let answer = try #require(mac.composers.startInNewWindow(.reply(hello.entry), from: model))
        let (writing, other) = try await show(answer, from: reading)
        defer { writing.close() }
        for _ in 0..<5 { try await writing.settle() }
        let editor = try #require(writing.firstResponder as? MarkdownTextView)
        #expect(editor.isEditable && editor.string.hasPrefix("Re: Hello"))
        // The letter can be read next to it.
        #expect(editors(in: reading).count == 1 && model.isLetterOpen)
        editor.insertText("Dear Ben", replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
        let composer = mac.composers.composer(in: other)
        #expect(composer.text.hasSuffix("Dear Ben"))

        // Its window has nothing else to show.
        #expect(writing.isVisible)
        composer.leave()
        try await mac.wait { !writing.isVisible }
        #expect(reading.isVisible && window.isVisible)
        #expect(try mac.app.vault?.drafts().count == 1)
    }

    /// The app quits after its last window, and the letter may still be on its way.
    @Test func theLastWindowStaysAfterItsLetter() async throws {
        let window = try await openFirst()
        defer { window.close() }
        let id = try #require(mac.composers.startInNewWindow(.blank, from: first()))
        let (writing, model) = try await show(id, from: window)
        defer { writing.close() }
        window.orderOut(nil)
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        mac.composers.composer(in: model).leave()
        for _ in 0..<5 { try await writing.settle() }
        #expect(writing.isVisible && !model.isWritingLetter && !model.isDone)
    }

    @Test func questionsAboutLettersAreAskedOnce() async throws {
        let window = try await openFirst()
        defer { window.close() }
        let (new, _) = try await openAnother("Secret plan", from: window)
        defer { new.close() }
        mac.letters.sheet = .macs
        try await mac.wait { new.attachedSheet != nil }
        #expect(window.attachedSheet == nil)
        mac.letters.sheet = nil
        try await mac.wait { new.attachedSheet == nil }
    }

    @Test func printingIsAboutTheWindowInFront() async throws {
        let window = try await openFirst()
        defer { window.close() }
        #expect(!printer.canPrint)
        let (new, model) = try await openAnother("Secret plan", from: window)
        defer { new.close() }
        #expect(printer.canPrint)
        var names: [String?] = []
        printer.run = { operation, whenDone in
            names.append(operation.jobTitle)
            whenDone()
        }
        await printer.print()
        #expect(names == ["Secret plan"] && printer.window == model.id)
        window.comeToFront()
        #expect(!printer.canPrint)
    }

    /// Without this, SwiftUI would hear nothing more of a window that has shown the lock screen.
    @Test func theWindowGetsItsDelegateBack() {
        final class Delegate: NSObject, NSWindowDelegate {}
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let delegate = Delegate(), view = WindowCloseGuard.GuardView()
        window.delegate = delegate
        window.contentView?.addSubview(view)
        #expect(window.delegate === view.guardingDelegate)
        view.removeFromSuperview()
        #expect(window.delegate === delegate)
    }
}
