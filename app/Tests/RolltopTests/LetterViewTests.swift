import AppKit
@testable import Rolltop
import RolltopCore
import RolltopEditor
@testable import RolltopNotes
@testable import RolltopTestSupport
import SwiftUI
import Testing

/// The lists of letters, and writing one in the main window, off the screen, used like a person would.
@MainActor
@Suite struct LetterViewTests {
    private let mac: TestMac
    private let settings: AppearanceSettings
    private let vault: TestVault
    /// The notes of `vault`, whose letters are made up.
    private let notes: NotesModel
    private let focusMode = FocusMode()
    private var parts: LetterParts { LetterParts(letters: mac.letters, composer: mac.composer, account: mac.flow) }

    init() throws {
        mac = try TestMac()
        settings = AppearanceSettings(defaults: mac.defaults, setAppearance: { _ in })
        vault = TestVault(try #require(mac.app.vault))
        vault.mail = [letter("Hello", from: "Ben"), letter("Older", from: "Cleo", isRead: true, date: .now.addingTimeInterval(-9000))]
        notes = NotesModel(vault: vault, defaults: mac.defaults)
    }

    private func signIn() async throws {
        mac.store.session = session("token")
        _ = mac.letters
        try await mac.flow.account.restore()
        try await mac.wait { mac.letters.isIdle }
    }

    private struct Mailbox: View {
        let notes: NotesModel
        let parts: LetterParts
        @FocusState private var pane: Pane?

        var body: some View {
            ZStack {
                MailboxView(model: notes, parts: parts, style: .standard, focusedPane: $pane)
                    .onAppear { pane = .noteList }
                if let open = notes.mailbox.openLetter {
                    LetterPane(open: open, mailbox: notes.mailbox, parts: parts, style: .standard)
                }
            }
        }
    }

    private func openMailbox(_ item: SidebarItem = .inbox) async throws -> KeyWindow {
        notes.selectSidebar(item)
        return try await KeyWindow.open(Mailbox(notes: notes, parts: parts), width: 700, height: 600)
    }

    /// The main window, with the letter that `composer` has begun.
    private func openMainWindow(width: CGFloat = 1000, height: CGFloat = 700) async throws -> KeyWindow {
        try await KeyWindow.open(Main(mac: mac, settings: settings, focusMode: focusMode), width: width, height: height)
    }

    private struct Main: View {
        let mac: TestMac
        let settings: AppearanceSettings
        let focusMode: FocusMode

        var body: some View {
            if let notes = mac.app.notes {
                MainWindow(
                    model: notes, settings: settings, focusMode: focusMode,
                    letters: LetterParts(letters: mac.letters, composer: mac.composer, account: mac.flow)
                )
            }
        }
    }

    /// Writes a note, opens it, and begins a letter with it.
    private func composeNote(_ text: String = "# Hello\n\nBen") throws -> UUID {
        try mac.write(text)
        let note = try #require(mac.app.notes?.notes.first?.id)
        mac.app.notes?.openNote(note)
        mac.composer.start(.note(note))
        return note
    }

    /// The editors that can be seen.
    private func editors(in window: NSWindow) -> [MarkdownTextView] {
        views(MarkdownTextView.self, in: window).filter { view in
            var isVisible = !view.isHiddenOrHasHiddenAncestor
            var parent: NSView? = view
            while let current = parent {
                if current.alphaValue == 0 || current.layer?.opacity == 0 { isVisible = false }
                parent = current.superview
            }
            return isVisible
        }
    }

    /// The name and the address that can be typed at the top of the letter.
    private func fields(in window: NSWindow) -> [PrivateTextView] { views(PrivateTextView.self, in: window) }

    private func field(_ label: String, in window: NSWindow) -> PrivateTextView? {
        fields(in: window).first { $0.accessibilityLabel() == label }
    }

    /// Letters are off on this Mac until the user types the password.
    private func turnOffLetters() async throws {
        mac.mail.onExchange = { _, _ in lettersReport(.NeedsPassword) }
        mac.letters.macDidWake()
        try await mac.wait { mac.letters.needsPassword && mac.letters.isIdle }
    }

    /// ⌘↩
    private func pressSend(in window: KeyWindow) async throws {
        #expect(window.performKeyEquivalent(with: try key("\r", 36, .command)))
        try await window.settle()
    }

    /// Puts the cursor at the end of the letter.
    private func editLetter(in window: KeyWindow) async throws -> MarkdownTextView {
        try await mac.wait { editors(in: window).count == 1 }
        let editor = try #require(editors(in: window).first)
        window.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        try await window.settle()
        return editor
    }

    private func views<V: NSView>(_ type: V.Type, in window: NSWindow) -> [V] {
        func all(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return all(in: window.contentView!).compactMap { $0 as? V }
    }

    /// Types where the keyboard focus is, until `isDone`.
    private func type(_ text: String, in window: KeyWindow, until isDone: () -> Bool) async throws {
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.insertText(text, replacementRange: editor.selectedRange())
        try await mac.wait(until: isDone)
        try await window.settle()
    }

    // MARK: The lists

    @Test func theKeyboardOpensALetterThatCannotBeChanged() async throws {
        try await signIn()
        let window = try await openMailbox()
        defer { window.close() }
        window.sendEvent(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\u{F701}", charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125
        )))
        try await mac.wait { notes.mailbox.selection == notes.mailbox.rows[0].id }
        try await window.press(.return)
        try await mac.wait { notes.mailbox.openLetter?.row.title == "Hello" && window.firstResponder is MarkdownTextView }
        #expect(notes.mailbox.unreadCount == 0)

        let text = try #require(window.firstResponder as? MarkdownTextView)
        #expect(text.string == "Hello\n\nText")
        #expect(!text.isEditable && text.isSelectable)
        text.selectAll(nil)
        text.perform(.bold)
        text.insertText("x", replacementRange: text.selectedRange())
        text.deleteBackward(nil)
        text.paste(nil)
        #expect(text.string == "Hello\n\nText")
        #expect(text.registeredDraggedTypes.isEmpty)
    }

    /// Only as far as needed, and not at all when something else changes.
    @Test func theListFollowsTheHighlightAndOtherwiseKeepsItsPlace() async throws {
        try await signIn()
        vault.mail = (0..<60).map { letter("Letter \($0)", date: .now.addingTimeInterval(-100 * Double($0))) }
        notes.takeInSyncedChanges()
        let window = try await openMailbox()
        defer { window.close() }
        let list = try #require(views(NSScrollView.self, in: window).first)
        func place() -> CGFloat { list.contentView.bounds.minY }
        let top = place(), mailbox = notes.mailbox
        mailbox.select(mailbox.rows[1].id)
        try await window.settle()
        #expect(place() == top)
        mailbox.select(mailbox.rows[40].id)
        try await mac.wait { place() > top + 500 }
        try await window.settle()
        let shown = place()

        // One is read on another Mac, and the last one is deleted there.
        vault.mail[39].entry.isRead = true
        vault.mail.removeLast()
        notes.takeInSyncedChanges()
        try await window.settle()
        #expect(place() == shown && mailbox.selection == mailbox.rows[40].id)
        mailbox.requestDeletion(of: mailbox.rows[40])
        mailbox.confirmDeletion()
        try await window.settle()
        #expect(place() == shown && mailbox.rows[40].title == "Letter 41" && mailbox.selection == mailbox.rows[40].id)
        mailbox.moveSelection(by: -40)
        try await mac.wait { place() == top }
    }

    @Test func aLetterWithoutATitleIsShownAsItWasWritten() async throws {
        try await signIn()
        let untitled = letter("", body: "Dear *Ada*,\n\nhello")
        vault.mail = [untitled]
        notes.takeInSyncedChanges()
        let window = try await openMailbox()
        defer { window.close() }
        #expect(notes.mailbox.rows.map(\.preview) == ["Dear Ada, hello"])
        notes.mailbox.open(untitled.entry.id)
        try await mac.wait { window.firstResponder is MarkdownTextView }
        let text = try #require(window.firstResponder as? MarkdownTextView)
        #expect(text.markdown == "Dear *Ada*,\n\nhello")
        #expect(text.string == "Dear Ada,\n\nhello")
        let font = text.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect(font?.pointSize == EditorStyle.standard.textSize)
    }

    /// Without an account too.
    @Test func theKeyboardOpensADraftForWriting() async throws {
        let id = try #require(mac.app.vault).saveDraft(id: nil, loadedBody: "", title: "", body: "# \n\nBen", answers: nil).entry.id
        let drafts = try #require(mac.app.notes)
        drafts.mailbox.reloadDrafts()
        drafts.selectSidebar(.drafts)
        let window = try await openMainWindow()
        defer { window.close() }
        #expect(drafts.mailbox.rows.map(\.title) == [""])
        drafts.mailbox.moveSelection(by: 1)
        try await mac.wait { drafts.focusedPane == .noteList }
        try await window.press(.return)
        try await mac.wait { mac.composer.source == .draft(id) }
        #expect(mac.composer.text.hasSuffix("Ben"))
    }

    @Test func aClickOpensALetter() async throws {
        try await signIn()
        let window = try await openMailbox()
        defer { window.close() }
        // In the first row, below the title.
        try await window.click(at: NSPoint(x: 300, y: window.contentLayoutRect.maxY - 150))
        try await mac.wait { notes.mailbox.openLetter?.row.title == "Hello" }
    }

    @Test func aClickOnNewLetterLeavesTheSelectedLetterUnread() async throws {
        try await signIn()
        let window = try await openMailbox()
        defer { window.close() }
        notes.mailbox.moveSelection(by: 1)
        // At the right of the Inbox heading.
        try await window.click(at: NSPoint(x: 590, y: window.contentLayoutRect.maxY - 74))
        #expect(mac.composer.source == .blank && mac.composer.recipient == .person)
        #expect(notes.mailbox.openLetter == nil && notes.mailbox.unreadCount == 1)
    }

    @Test func withoutAnAccountTheMailboxOffersOne() async throws {
        vault.mail = []
        notes.takeInSyncedChanges()
        let window = try await openMailbox()
        defer { window.close() }
        try await window.press(.tab) // New Letter
        try await window.press(.tab)
        try await window.press(.space)
        try await mac.wait { mac.flow.screen == .signUp }
    }

    // MARK: Writing

    @Test(arguments: [SidebarItem.inbox, .drafts, .sent])
    func aNewLetterStartsInTheMailboxWithoutAnAccount(_ item: SidebarItem) async throws {
        let model = try #require(mac.app.notes)
        model.selectSidebar(item)
        let window = try await openMainWindow()
        defer { window.close() }
        #expect(window.toolbar?.items.contains { $0.label == "New Letter" && $0.isVisible } == true)
        try await window.press(.tab)
        try await window.press(.return)
        try await mac.wait { mac.composer.source == .blank && window.firstResponder is MarkdownTextView }
        try await type("Dear Ben,", in: window) { mac.composer.text == "Dear Ben," }
        mac.composer.saveDraft()
        #expect(model.sidebarSelection == item && model.openNoteID == nil)
        #expect(model.mailbox.drafts.map(\.preview) == ["Dear Ben,"])
        model.selectSidebar(.allNotes)
        #expect(model.notes.isEmpty)
    }

    @Test func sendingANoteWithTheKeyboard() async throws {
        try await signIn()
        try mac.write("# Hello\n\nBen")
        let main = try #require(mac.app.notes)
        let note = try #require(main.notes.first?.id)
        let window = try await openMainWindow()
        defer { window.close() }
        // As in the app, where the text goes on under the toolbar.
        window.styleMask.insert(.fullSizeContentView)
        main.openNote(note)
        try await mac.wait { window.firstResponder is MarkdownTextView }
        let noteEditor = try #require(window.firstResponder as? MarkdownTextView)
        noteEditor.setSelectedRange(NSRange(location: 4, length: 0))
        let place = try await firstLine(of: noteEditor, in: window)
        focusMode.enter()

        mac.composer.start(.note(note))
        try await window.settle()
        #expect(!focusMode.isOn)
        #expect(editors(in: window).map(\.string) == ["Hello\n\nBen"])
        #expect(!editors(in: window).contains(noteEditor))
        // It looks like the note, below whom it goes to.
        let editor = try #require(editors(in: window).first)
        try await mac.wait { window.firstResponder === editor }
        let letterPlace = try await firstLine(of: editor, in: window)
        #expect(letterPlace.x == place.x && letterPlace.y < place.y)
        #expect(fields(in: window).map(\.string) == ["", ""])

        // Nobody gets it yet.
        try await pressSend(in: window)
        #expect(mac.composer.failedField == .name && mac.mail.written.isEmpty)
        #expect(window.firstResponder === field("Name", in: window))
        try await type("Ben Jonson", in: window) { mac.composer.name == "Ben Jonson" }
        try await window.press(.tab)
        #expect(mac.composer.failure == nil)
        try await type("221B Baker Street", in: window) { mac.composer.address == "221B Baker Street" }
        try await pressSend(in: window)
        // The note goes on where it was.
        try await mac.wait { mac.composer.source == nil }
        try await mac.wait { window.firstResponder === noteEditor }
        #expect(editors(in: window) == [noteEditor])
        #expect(noteEditor.selectedRange().location == 4)
        #expect(main.openNoteID == note && main.notes.count == 1)
    }

    private func key(_ characters: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: isRepeat, keyCode: code
        ))
    }

    /// Where a text begins in the window.
    private func firstLine(of editor: NSTextView, in window: KeyWindow) async throws -> NSPoint {
        try await window.settle()
        let frame = editor.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        return window.convertFromScreen(frame).origin
    }

    @Test func addressingWithTheKeyboard() async throws {
        try await signIn()
        mac.composer.start(.blank)
        let window = try await openMainWindow()
        defer { window.close() }
        let name = try #require(field("Name", in: window)), address = try #require(field("Address", in: window))
        #expect(window.firstResponder === name)
        try await type("Ben Jonson", in: window) { mac.composer.name == "Ben Jonson" }
        try await window.press(.return)
        #expect(window.firstResponder === address && mac.composer.name == "Ben Jonson")
        try await type("221B Baker Street", in: window) { mac.composer.address == "221B Baker Street" }
        let height = address.frame.height
        try await window.press(.return)
        try await type("London", in: window) { mac.composer.address == "221B Baker Street\nLondon" }
        #expect(address.frame.height > height * 1.5)
        try await window.press(.tab)
        let letter = try #require(editors(in: window).first)
        #expect(window.firstResponder === letter && mac.composer.address == "221B Baker Street\nLondon")
        try await type("Dear Ben,", in: window) { mac.composer.text == "Dear Ben," }

        // And back again.
        window.sendEvent(try key("\u{19}", 48, .shift))
        try await window.settle()
        #expect(window.firstResponder === address)
        window.sendEvent(try key("\u{19}", 48, .shift))
        try await window.settle()
        #expect(window.firstResponder === name && mac.composer.text == "Dear Ben,")
        #expect(mac.mail.written.isEmpty)
        try await pressSend(in: window)
        try await mac.wait { mac.composer.source == nil }
        #expect(mac.mail.written.map(\.recipient) == [.person(name: "Ben Jonson", address: "221B Baker Street\nLondon")])
    }

    /// Whatever the user has turned on for all other texts.
    @Test func nothingLearnsOrSuggestsAnAddress() async throws {
        try await signIn()
        mac.composer.start(.blank)
        let window = try await openMainWindow()
        defer { window.close() }
        #expect(fields(in: window).count == 2)
        for field in fields(in: window) {
            for action in [
                #selector(NSTextView.toggleContinuousSpellChecking(_:)), #selector(NSTextView.toggleGrammarChecking(_:)),
                #selector(NSTextView.toggleAutomaticSpellingCorrection(_:)), #selector(NSTextView.toggleAutomaticTextReplacement(_:)),
                #selector(NSTextView.showGuessPanel(_:)), #selector(NSTextView.orderFrontSubstitutionsPanel(_:)),
            ] {
                #expect(!field.validateUserInterfaceItem(NSMenuItem(title: "", action: action, keyEquivalent: "")))
            }
            field.isContinuousSpellCheckingEnabled = true
            field.isAutomaticTextReplacementEnabled = true
            #expect(!field.isContinuousSpellCheckingEnabled && !field.isGrammarCheckingEnabled)
            #expect(!field.isAutomaticSpellingCorrectionEnabled && !field.isAutomaticTextReplacementEnabled)
            #expect(!field.isAutomaticTextCompletionEnabled && !field.isAutomaticDataDetectionEnabled && !field.isAutomaticLinkDetectionEnabled)
            #expect(!field.isAutomaticQuoteSubstitutionEnabled && !field.isAutomaticDashSubstitutionEnabled)
            #expect(field.contentType == nil && field.inlinePredictionType == .no && field.mathExpressionCompletionType == .no)
            #expect(field.writingToolsBehavior == .none && field.enabledTextCheckingTypes == 0)
            let menu = try #require(field.menu(for: try key("", 0)))
            #expect(menu.items.map(\.title) == ["Cut", "Copy", "Paste"])
        }
    }

    @Test func whatIsPastedIsPlainText() async throws {
        try await signIn()
        mac.composer.start(.blank)
        let window = try await openMainWindow()
        defer { window.close() }
        let name = try #require(field("Name", in: window)), address = try #require(field("Address", in: window))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let rich = NSAttributedString(string: "221B Baker Street\r\nLondon\n", attributes: [.font: NSFont.boldSystemFont(ofSize: 40)])
        pasteboard.clearContents()
        pasteboard.declareTypes([.rtf, .string], owner: nil)
        pasteboard.setData(rich.rtf(from: NSRange(location: 0, length: rich.length)), forType: .rtf)
        pasteboard.setString(rich.string, forType: .string)
        #expect(address.readSelection(from: pasteboard))
        #expect(name.readSelection(from: pasteboard))
        try await window.settle()
        #expect(mac.composer.address == "221B Baker Street\nLondon" && mac.composer.name == "221B Baker Street London")
        #expect((address.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize == CGFloat(settings.textSize))
        #expect(address.textStorage?.string == "221B Baker Street\nLondon")
        address.undoManager?.undo()
        #expect(mac.composer.address.isEmpty)
        // It would only hold up the app.
        address.insertText(String(repeating: "x", count: 100_000), replacementRange: address.selectedRange())
        #expect(mac.composer.address.isEmpty)
    }

    @Test func aHeldDownKeyDoesNotSend() async throws {
        try await signIn()
        _ = try composeNote()
        (mac.composer.name, mac.composer.address) = ("Ben Jonson", "221B Baker Street")
        LetterBar.send(mac.composer, for: try key("\r", 36, .command, isRepeat: true))
        #expect(mac.composer.source != nil && !mac.composer.isSending)
        LetterBar.send(mac.composer, for: try key("\r", 36, .command))
        try await mac.wait { mac.composer.source == nil }
        #expect(mac.mail.written.count == 1)
    }

    private static let people = [
        Contact(id: UUID(), name: "", isNameConfirmed: false),
        Contact(id: UUID(), name: "Ben Jonson", isNameConfirmed: true, address: "221B Baker Street\nLondon"),
        Contact(id: UUID(), name: "Benedetta", isNameConfirmed: false),
        Contact(id: UUID(), name: "Cleo", isNameConfirmed: true),
    ]

    /// Signs in to a vault with `people`, and begins a letter.
    private func openLetterWithContacts() async throws -> KeyWindow {
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
        _ = mac.letters
        mac.app.contents = {
            let vault = TestVault($0)
            vault.people = Self.people
            return vault
        }
        try await mac.flow.account.turnOnLock(password: "password")
        try mac.flow.account.lockNow()
        #expect(await mac.unlock(password: "password") == nil)
        try await mac.wait { mac.letters.isIdle }
        mac.composer.start(.blank)
        return try await openMainWindow()
    }

    private func pressArrow(_ key: Int, in window: KeyWindow) async throws {
        let character = String(UnicodeScalar(key)!)
        window.sendEvent(try self.key(character, key == NSUpArrowFunctionKey ? 126 : 125, [.function, .numericPad]))
        try await window.settle()
    }

    @Test func theNameFindsContacts() async throws {
        let window = try await openLetterWithContacts()
        defer { window.close() }
        let composer = mac.composer
        let name = try #require(field("Name", in: window)), address = try #require(field("Address", in: window))
        #expect(!composer.suggestions.isOpen)
        try await type("ben", in: window) { composer.suggestions.contacts == Array(Self.people[1...2]) }
        // Return only goes on, because someone new can have a name like this.
        try await window.press(.return)
        #expect(window.firstResponder === address && composer.recipient == .person && !composer.suggestions.isOpen)

        window.makeFirstResponder(name)
        try await type("e", in: window) { composer.suggestions.contacts == [Self.people[2]] }
        // Esc closes only the list.
        try await window.press(.escape)
        #expect(composer.source == .blank && !composer.suggestions.isOpen && composer.name == "bene")
        name.deleteBackward(nil)
        try await mac.wait { composer.suggestions.contacts.count == 2 }
        try await pressArrow(NSDownArrowFunctionKey, in: window)
        #expect(composer.suggestions.highlighted == 0 && window.firstResponder === name)
        try await window.press(.return)
        #expect(composer.recipient == .contact(Self.people[1].id) && !composer.suggestions.isOpen && composer.isInContacts)
        #expect(name.string == "Ben Jonson" && address.string == "221B Baker Street\nLondon")
        let letter = try #require(editors(in: window).first)
        #expect(window.firstResponder === letter)

        // Another name is someone else, who doesn't live there.
        window.makeFirstResponder(name)
        name.setSelectedRange(NSRange(location: name.string.utf16.count, length: 0))
        try await type("s", in: window) { composer.name == "Ben Jonsons" }
        #expect(composer.recipient == .person && address.string.isEmpty && !composer.isInContacts)
        name.deleteBackward(nil)
        try await mac.wait { composer.suggestions.contacts == [Self.people[1]] }
        try await window.settle()
        // A click chooses too. The list begins right below the name.
        let place = name.convert(NSPoint(x: 40, y: name.bounds.maxY + 30), to: nil)
        try await window.click(at: place)
        #expect(composer.recipient == .contact(Self.people[1].id) && window.firstResponder === letter)
        try await type("Dear Ben", in: window) { composer.text == "Dear Ben" }
        try await pressSend(in: window)
        #expect(mac.mail.written.map(\.recipient) == [.contact(id: Self.people[1].id)])
    }

    @Test func theAddressBookFindsAndChoosesAContact() async throws {
        let window = try await openLetterWithContacts()
        defer { window.close() }
        window.sendEvent(try key("\u{19}", 48, .shift))
        try await window.settle()
        #expect(!(window.firstResponder is NSTextView))
        try await window.press(.space)
        try await mac.wait { window.attachedSheet != nil }
        let sheet = try #require(window.attachedSheet)
        try await mac.wait { sheet.firstResponder is PrivateTextView }
        let search = try #require(sheet.firstResponder as? PrivateTextView)
        #expect(search.accessibilityLabel() == "Search contacts")
        search.insertText("cleo", replacementRange: search.selectedRange())
        try await window.settle()
        search.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await mac.wait { window.attachedSheet == nil }
        #expect(mac.composer.recipient == .contact(Self.people[3].id))
        // Rolltop doesn't know it, and the letter needs none.
        try await window.settle()
        #expect(field("Name", in: window)?.string == "Cleo" && field("Address", in: window)?.string == "")
        #expect(field("Address", in: window)?.accessibilityPlaceholderValue() == "Address not known")
        try await type("Dear Cleo", in: window) { mac.composer.text == "Dear Cleo" }
        try await pressSend(in: window)
        #expect(mac.mail.written.map(\.recipient) == [.contact(id: Self.people[3].id)])
    }

    @Test func aClickOutsideOrTheXClosesTheAddressBook() async throws {
        let window = try await openLetterWithContacts()
        defer { window.close() }

        /// As the app gets it from macOS, so that it goes by the event monitors first.
        func click(_ point: NSPoint, in clicked: NSWindow) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.sendEvent(try #require(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: clicked.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                )))
                try await window.settle()
            }
        }

        func openAddressBook() async throws -> NSWindow {
            let name = try #require(field("Name", in: window))
            window.makeFirstResponder(name)
            window.sendEvent(try key("\u{19}", 48, .shift))
            try await window.settle()
            try await window.press(.space)
            try await mac.wait { window.attachedSheet?.firstResponder is PrivateTextView }
            return try #require(window.attachedSheet)
        }

        var sheet = try await openAddressBook()
        // A click in it, on its title, leaves it open.
        try await click(NSPoint(x: 60, y: sheet.frame.height - 35), in: sheet)
        #expect(window.attachedSheet === sheet)
        try await click(NSPoint(x: 5, y: 5), in: window)
        try await mac.wait { window.attachedSheet == nil }

        sheet = try await openAddressBook()
        let content = try #require(sheet.contentView)
        let search = try #require(sheet.firstResponder as? PrivateTextView)
        // The X is above the end of the search field.
        let end = search.convert(NSPoint(x: search.bounds.maxX, y: search.bounds.minY), to: nil)
        try await click(NSPoint(x: end.x, y: (end.y + content.bounds.height) / 2), in: sheet)
        try await mac.wait { window.attachedSheet == nil }
        #expect(mac.composer.source == .blank && mac.composer.recipient == .person)
    }

    @Test func aReplyOnlySaysWhomItGoesTo() async throws {
        try await signIn()
        mac.composer.start(.reply(vault.mail[0].entry))
        let window = try await openMainWindow()
        defer { window.close() }
        #expect(fields(in: window).isEmpty)
        #expect(window.firstResponder === editors(in: window).first)
        try await pressSend(in: window)
        try await mac.wait { mac.composer.source == nil }
        #expect(mac.mail.written.map(\.recipient) == [.reply(letter: vault.mail[0].entry.id)])
    }

    @Test func thePasswordIsAskedForOnlyWhileLettersAreOff() async throws {
        try await signIn()
        try await turnOffLetters()
        mac.composer.start(.reply(vault.mail[0].entry))
        let window = try await openMainWindow()
        defer { window.close() }
        // The text would move if this came while the user writes.
        #expect(views(NSSecureTextField.self, in: window).isEmpty)
        try await pressSend(in: window)
        #expect(mac.composer.failedField == .password && mac.mail.passwords.isEmpty)
        let password = try #require(views(NSSecureTextField.self, in: window).first)
        try await mac.wait { password.currentEditor() != nil && window.firstResponder === password.currentEditor() }
        mac.mail.passwordError = .WrongPassword
        try await type("wrong", in: window) { mac.composer.password == "wrong" }
        try await pressSend(in: window)
        try await mac.wait { mac.composer.failedField == .password && mac.mail.passwords == ["wrong"] }
        #expect(mac.composer.source != nil && mac.mail.written.isEmpty)

        // Escape stops the next try, and then closes the letter.
        let gate = Gate()
        mac.mail.passwordError = nil
        mac.mail.onTurnOn = { await gate.wait() }
        try await pressSend(in: window)
        try await mac.wait { mac.mail.passwords.count == 2 }
        #expect(mac.composer.isSending)
        try await window.press(.escape)
        #expect(!mac.composer.isSending && mac.composer.source != nil)
        try await window.press(.escape)
        #expect(mac.composer.source == nil)
        gate.open()
        try await window.settle()
        #expect(mac.mail.written.isEmpty)
    }

    /// Somebody who signed in before Rolltop kept the user's address, with letters turned off too.
    @Test func theUsersAddressIsAskedForWithTheKeyboard() async throws {
        mac.store.session = sessionWithoutAddress("token")
        _ = mac.letters
        try await mac.flow.account.restore()
        try await turnOffLetters()
        mac.composer.start(.reply(vault.mail[0].entry))
        let window = try await openMainWindow()
        defer { window.close() }
        #expect(field("Your address", in: window) == nil)
        try await pressSend(in: window)
        try await mac.wait { window.firstResponder is PrivateTextView }
        let own = try #require(window.firstResponder as? PrivateTextView)
        #expect(own.accessibilityLabel() == "Your address" && own.accessibilityHelp() == mac.composer.failure)
        #expect(!own.isAutomaticTextCompletionEnabled && own.contentType == nil && own.inlinePredictionType == .no)
        try await type("12 Shady Lane,", in: window) { mac.composer.ownAddress == "12 Shady Lane," }
        own.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await type("London", in: window) { mac.composer.ownAddress == "12 Shady Lane,\nLondon" }

        // Tab goes on to the password and to the text, and Shift-Tab back again.
        let password = try #require(views(NSSecureTextField.self, in: window).first)
        own.doCommand(by: #selector(NSResponder.insertTab(_:)))
        try await mac.wait { password.currentEditor() != nil && window.firstResponder === password.currentEditor() }
        mac.composer.password = "password"
        mac.mail.onExchange = { letters, _ in
            letters.waiting = []
            return lettersReport()
        }
        try await pressSend(in: window)
        try await mac.wait { mac.composer.source == nil && mac.letters.isIdle }
        #expect(mac.mail.written.count == 1)
        mac.composer.start(.reply(vault.mail[0].entry))
        try await window.settle()
        try await pressSend(in: window)
        try await mac.wait { mac.mail.written.count == 2 }
    }

    @Test func anOpenLetterShowsTheAddressOnceItIsKnown() async throws {
        vault.people = [Contact(id: lettersContact, name: "Ben", isNameConfirmed: false)]
        notes.takeInLetters()
        let window = try await openMailbox()
        defer { window.close() }
        notes.mailbox.open(notes.mailbox.rows[0].id)
        try await window.settle()
        let editor = try #require(views(MarkdownTextView.self, in: window).first?.enclosingScrollView)
        let height = editor.frame.height
        vault.people[0].address = "221B Baker Street\nLondon"
        notes.takeInLetters()
        try await mac.wait { editor.frame.height < height - 20 }
    }

    @Test func aFirstLetterHasAnIconAfterTheName() async throws {
        let window = try await openMailbox()
        defer { window.close() }
        func image() throws -> Data {
            let view = window.contentView!
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            return try #require(bitmap.representation(using: .png, properties: [:]))
        }
        func image(isFirst: Bool) async throws -> Data {
            vault.mail[0].entry.isFirstFromSender = isFirst
            notes.takeInLetters()
            try await window.settle()
            return try image()
        }
        for isOpen in [false, true] {
            if isOpen { notes.mailbox.open(notes.mailbox.rows[0].id) }
            let without = try await image(isFirst: false)
            #expect(try await image(isFirst: true) != without)
            #expect(try await image(isFirst: false) == without)
        }
    }

    @Test func withoutAnAccountTheLetterOffersOne() async throws {
        _ = try composeNote()
        let window = try await openMainWindow()
        defer { window.close() }
        #expect(fields(in: window).isEmpty && window.firstResponder === editors(in: window).first)
        try await pressSend(in: window)
        #expect(mac.composer.failedField == .account)
        try await window.press(.space)
        try await mac.wait { mac.flow.screen == .signUp }
        #expect(mac.composer.source != nil)
        try await signIn()
        try await window.settle()
        #expect(fields(in: window).count == 2 && mac.composer.failure == nil)
    }

    /// Whatever is typed above or below.
    @Test func theAddressAndTheTextLeaveEachOtherAlone() async throws {
        try await signIn()
        _ = try composeNote()
        let window = try await openMainWindow()
        defer { window.close() }
        let letter = try await editLetter(in: window), address = try #require(field("Address", in: window))
        let frame = letter.convert(letter.bounds, to: nil)
        for i in 1...5 { try await type("x", in: window) { mac.composer.text.hasSuffix(String(repeating: "x", count: i)) } }
        #expect(letter.convert(letter.bounds, to: nil) == frame)
        window.makeFirstResponder(address)
        try await type("221B Baker Street", in: window) { mac.composer.address == "221B Baker Street" }
        #expect(letter.convert(letter.bounds, to: nil) == frame)
        #expect(field("Address", in: window) === address && editors(in: window) == [letter])
    }

    /// With everything that can be above it.
    @Test(arguments: [12.0, 17, 28]) func aLongAddressLeavesRoomForTheText(textSize: Double) async throws {
        settings.textSize = textSize
        try await signIn()
        try await turnOffLetters()
        _ = try composeNote()
        (mac.composer.name, mac.composer.address) = ("Ben Jonson", (1...30).map { "Line \($0)" }.joined(separator: "\n"))
        mac.app.notes?.sidebar.isShown = false
        let window = try await openMainWindow(width: 380, height: 360)
        defer { window.close() }
        try await pressSend(in: window)
        let letter = try #require(editors(in: window).first?.enclosingScrollView), address = try #require(field("Address", in: window))
        #expect(letter.frame.height >= 360 * 0.3)
        // The cursor stays in sight.
        window.makeFirstResponder(address)
        address.setSelectedRange(NSRange(location: address.string.utf16.count, length: 0))
        try await type("\nEngland", in: window) { mac.composer.address.hasSuffix("England") }
        try await mac.wait { address.visibleRect.maxY > address.bounds.maxY - 3 }
        let cursor = window.convertFromScreen(address.firstRect(forCharacterRange: address.selectedRange(), actualRange: nil))
        let bottom = letter.convert(letter.bounds, to: nil).maxY
        #expect(cursor.height > 0 && cursor.minY >= bottom - 1 && cursor.maxY <= 360)
    }

    @Test(arguments: [NSSize(width: 380, height: 360), NSSize(width: 1000, height: 700)], [12.0, 17, 28])
    func theButtonsDoNotHideTheEnd(size: NSSize, textSize: Double) async throws {
        settings.textSize = textSize
        _ = try composeNote("# Hello\n\n" + (1...80).map { "Line \($0)" }.joined(separator: "\n\n"))
        mac.app.notes?.sidebar.isShown = size.width > 380
        let window = try await openMainWindow(width: size.width, height: size.height)
        defer { window.close() }
        let editor = try await editLetter(in: window)
        try await type(" and the end", in: window) { mac.composer.text.hasSuffix(" and the end") }
        editor.scrollRangeToVisible(editor.selectedRange())
        try await window.settle()
        let cursor = window.convertFromScreen(editor.firstRect(forCharacterRange: editor.selectedRange(), actualRange: nil))
        #expect(cursor.height > 0 && cursor.minY >= LetterBar.room(settings) - LetterBar.margin)
        #expect(cursor.maxY < size.height)
    }

    @Test(arguments: [true, false]) func theButtonsWorkWithTheKeyboard(isNoteOpen: Bool) async throws {
        let window = try await openMainWindow()
        defer { window.close() }
        try mac.write("# Hello\n\nBen")
        let note = try #require(mac.app.notes?.notes.first?.id)
        if isNoteOpen { mac.app.notes?.openNote(note) }
        try await window.settle()
        mac.composer.start(.note(note))
        _ = try await editLetter(in: window)
        // Out of the text, where Tab indents a list.
        window.sendEvent(try key("\t", 48, .control))
        try await window.settle()
        #expect(!(window.firstResponder is MarkdownTextView))
        // Discard is the first button.
        try await window.press(.space)
        try await mac.wait { mac.composer.source == nil }
        #expect(try mac.app.vault?.drafts().isEmpty == true)
        #expect(try mac.app.vault?.note(id: note).body == "# Hello\n\nBen")
    }

    @Test func aReturnedLetterShowsWithoutTakingTheFocus() async throws {
        try await signIn()
        mac.mail.onExchange = { letters, _ in
            for index in letters.waiting.indices { letters.waiting[index].status = .noSuchPerson }
            return lettersReport()
        }
        _ = try composeNote()
        (mac.composer.name, mac.composer.address) = ("Ben", "221B Baker Street")
        let window = try await openMainWindow()
        defer { window.close() }
        mac.composer.send()
        try await mac.wait { mac.letters.returned != nil && window.firstResponder is MarkdownTextView }
        let focused = window.firstResponder
        try await window.settle()
        #expect(window.firstResponder === focused)
        mac.composer.start(.waiting(try #require(mac.letters.returned)))
        try await mac.wait { window.firstResponder === field("Name", in: window) && window.firstResponder != nil }
        #expect(mac.composer.failedField == .name && field("Address", in: window)?.string == "221B Baker Street")
    }

    @Test func theCopyIsEditedAndTheNoteIsNot() async throws {
        try await signIn()
        let note = try composeNote()
        let window = try await openMainWindow()
        defer { window.close() }
        let editor = try await editLetter(in: window)
        try await type("!", in: window) { mac.composer.text == "# Hello\n\nBen!" }
        editor.setSelectedRange(NSRange(location: 7, length: 3))
        let bold = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "b", charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11
        ))
        #expect(window.performKeyEquivalent(with: bold))
        #expect(mac.composer.text == "# Hello\n\n**Ben**!")
        // A failure leaves the editor as it is, with its undo steps.
        mac.mail.writeError = .TooLarge
        (mac.composer.name, mac.composer.address) = ("Ben", "221B Baker Street")
        mac.composer.send()
        #expect(mac.composer.isSending)
        try await mac.wait { mac.composer.failure != nil }
        try await mac.wait { window.firstResponder === editor && editor.isEditable }
        #expect(editor.undoManager?.canUndo == true)
        #expect(mac.app.notes?.text == "# Hello\n\nBen")
        #expect(try mac.app.vault?.note(id: note).body == "# Hello\n\nBen")
    }

    @Test(arguments: ["Backspace", "Body Text", "all of it"]) func theHeadingCanBeTakenAwayAndComesBack(way: String) async throws {
        try await signIn()
        let note = try composeNote()
        let window = try await openMainWindow()
        defer { window.close() }
        let editor = try await editLetter(in: window)
        func selectStart(_ length: Int = 0) { editor.setSelectedRange(NSRange(location: 0, length: length)) }
        func event(_ body: () -> Void) async throws {
            body()
            // Undo takes back what was done in one turn of the run loop.
            try await window.settle()
        }
        switch way {
        case "Backspace":
            selectStart()
            try await event { editor.deleteBackward(nil) }
            #expect(mac.composer.text == "Hello\n\nBen")
        case "Body Text":
            selectStart()
            try await event { editor.perform(.heading(0)) }
            #expect(mac.composer.text == "Hello\n\nBen")
        default:
            // With the empty line below it.
            selectStart(7)
            try await event { editor.deleteBackward(nil) }
            #expect(mac.composer.text == "Ben" && editor.string == "Ben")
        }
        #expect(mac.composer.title == "")
        try await event { editor.undoManager?.undo() }
        #expect(mac.composer.text == "# Hello\n\nBen" && mac.composer.title == "Hello")
        try await event { editor.undoManager?.redo() }
        #expect(mac.composer.title == "")
        // The note keeps its title line.
        #expect(mac.app.notes?.text == "# Hello\n\nBen")
        #expect(try mac.app.vault?.note(id: note).body == "# Hello\n\nBen")
    }

    @Test func anAnswerToALetterWithoutATitleStartsEmpty() async throws {
        try await signIn()
        mac.composer.start(.reply(letter("", body: "Dear Ada").entry))
        let window = try await openMainWindow()
        defer { window.close() }
        let editor = try await editLetter(in: window)
        #expect(editor.string.isEmpty)
        try await type("Hi", in: window) { mac.composer.text == "Hi" }
        #expect(editor.string == "Hi")
    }

    @Test func escapeClosesTheLetterButTheEmojiListFirst() async throws {
        try await signIn()
        mac.composer.start(.reply(vault.mail[0].entry))
        let window = try await openMainWindow()
        defer { window.close() }
        let editor = try await editLetter(in: window)
        #expect(editor.string == "Re: Hello\n\n")
        try await type("Hi :smil", in: window) { mac.composer.text.hasSuffix("Hi :smil") }
        try await mac.wait { window.childWindows?.isEmpty == false }
        try await window.press(.escape)
        #expect(mac.composer.source != nil)
        #expect(window.childWindows?.isEmpty != false)
        try await window.press(.escape)
        #expect(mac.composer.source == nil)
        #expect(mac.app.notes?.mailbox.drafts.map(\.title) == ["Re: Hello"])
        try await mac.wait { mac.app.notes?.focusedPane == .noteList }
        #expect(editors(in: window).isEmpty)
    }

    @Test func escapeWorksWithAndWithoutAnAccount() async throws {
        let window = try await openMainWindow()
        defer { window.close() }
        _ = try composeNote()
        try await window.settle()
        try await window.press(.escape)
        #expect(mac.composer.source == nil)

        try await signIn()
        mac.composer.start(.note(try #require(mac.app.notes?.openNoteID)))
        try await window.settle()
        #expect(window.firstResponder === editors(in: window).first)
        try await window.press(.escape)
        #expect(mac.composer.source == nil)
    }

    @Test func aReplyGoesBackToTheLetter() async throws {
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
        try await mac.flow.account.turnOnLock(password: "password")
        _ = mac.letters
        try mac.flow.account.lockNow()
        let mail = vault.mail
        mac.app.contents = {
            let vault = TestVault($0)
            vault.mail = mail
            return vault
        }
        #expect(await mac.unlock(password: "password") == nil)
        let main = try #require(mac.app.notes)
        main.selectSidebar(.inbox)
        let window = try await openMainWindow()
        defer { window.close() }
        main.mailbox.open(mail[0].entry.id)
        try await mac.wait { window.firstResponder is MarkdownTextView }
        let reading = window.firstResponder
        guard case .letter(let entry) = main.letterTarget else {
            Issue.record("No letter is open")
            return
        }
        mac.composer.start(.reply(entry))
        try await mac.wait { window.firstResponder is MarkdownTextView && window.firstResponder !== reading }
        #expect(editors(in: window).map(\.string) == ["Re: Hello\n\n"])
        #expect(main.letterTarget == nil)
        try await window.press(.escape)
        try await mac.wait { window.firstResponder === reading }
        #expect(main.isLetterOpen)
    }

    @Test func theCoveredNoteCannotBeChangedByAccidentButSyncs() async throws {
        try await signIn()
        let note = try composeNote()
        let window = try await openMainWindow()
        defer { window.close() }
        let editor = try await editLetter(in: window)
        func noteEditor() -> MarkdownTextView? {
            views(MarkdownTextView.self, in: window).first { !editors(in: window).contains($0) }
        }
        // It's only transparent, so a drop beside the letter's text would reach it.
        let covered = try #require(noteEditor())
        #expect(!covered.isEditable && covered.registeredDraggedTypes.isEmpty)

        _ = try mac.app.vault?.saveNote(id: note, loadedBody: "# Hello\n\nBen", title: "Hello", body: "# Hello\n\nCleo")
        mac.app.notes?.takeInSyncedChanges()
        try await window.settle()
        #expect(mac.composer.text == "# Hello\n\nBen")
        #expect(noteEditor()?.string == "Hello\n\nCleo" && noteEditor()?.isEditable == false)
        #expect(window.firstResponder === editor)
        try await window.press(.escape)
        try await window.settle()
        #expect(editors(in: window).map(\.string) == ["Hello\n\nCleo"])
        #expect(editors(in: window).first?.isEditable == true)
        #expect(mac.app.notes?.notes.count == 1)
    }

    @Test func closingTheWindowKeepsTheLetter() async throws {
        try await signIn()
        let note = try composeNote()
        let window = try await openMainWindow()
        defer { window.close() }
        _ = try await editLetter(in: window)
        try await type("!", in: window) { mac.composer.text.hasSuffix("!") }
        #expect(window.delegate!.windowShouldClose!(window))
        let kept = try #require(mac.app.vault?.drafts().first)
        #expect(try mac.app.vault?.draft(id: kept.id).body == "# Hello\n\nBen!")
        #expect(try mac.app.vault?.note(id: note).body == "# Hello\n\nBen")
    }

    @Test func lockingClosesTheLetterAndKeepsIt() async throws {
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
        try await mac.flow.account.turnOnLock(password: "password")
        _ = mac.letters
        mac.composer.start(.reply(vault.mail[0].entry))
        let window = try await openMainWindow()
        defer { window.close() }
        _ = try await editLetter(in: window)
        try await type("Half a letter", in: window) { mac.composer.text.hasSuffix("Half a letter") }

        // The steps of Lock Now.
        #expect(saveBeforeClosing(mac.composer))
        mac.composer.stop()
        try mac.flow.account.lockNow()
        try await mac.wait { views(MarkdownTextView.self, in: window).isEmpty }
        #expect(mac.composer.source == nil && mac.composer.text.isEmpty)

        #expect(await mac.unlock(password: "password") == nil)
        #expect(mac.app.notes?.isWritingLetter == false)
        let draft = try #require(mac.app.notes?.mailbox.drafts.first)
        #expect(try mac.app.vault?.draft(id: draft.id).body == "# Re: Hello\n\nHalf a letter")
        #expect(mac.app.notes?.notes.isEmpty == true)
    }
}
