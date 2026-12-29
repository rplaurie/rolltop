import AppKit
import PDFKit
@testable import Rolltop
import RolltopCore
import RolltopEditor
@testable import RolltopNotes
@testable import RolltopTestSupport
import SwiftUI
import Testing

/// The account window, off the screen, used with the keyboard as far as possible.
@MainActor
@Suite struct AccountWindowTests {
    private let mac: TestMac
    private let settingsDomain = SettingsDomain()
    private let settings: AppearanceSettings
    private var flow: AccountFlow { mac.flow }

    init() throws {
        mac = try TestMac()
        settings = AppearanceSettings(defaults: settingsDomain.defaults, setAppearance: { _ in })
        mac.client.signUp.words = (1...24).map { "word\($0)" }.joined(separator: " ")
    }

    private final class Closing {
        var count = 0
        var questions: [AccountFlow.Question] = []
        var answer = true
    }

    private func open(_ screen: AccountFlow.Screen, closing: Closing = Closing()) async throws -> KeyWindow {
        flow.open(screen)
        let view = AccountWindow(flow: flow, settings: settings) {
            closing.questions.append($0)
            return closing.answer
        } close: {
            closing.count += 1
        }
        let window = try await KeyWindow.open(view, width: 500, height: 600)
        // Every screen that these tests open starts in its first field.
        try await waitForFocus(inField: 0, in: window)
        return window
    }

    /// From top to bottom.
    private func fields(in window: NSWindow) -> [NSTextField] {
        func all(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        func top(_ view: NSView) -> CGFloat { view.convert(view.bounds, to: nil).maxY }
        return all(in: window.contentView!).compactMap { $0 as? NSTextField }.filter(\.isEditable)
            .sorted { top($0) > top($1) }
    }

    /// Waits until the keyboard types into the field at `index`, of `count` if the screen
    /// before it has another number.
    private func waitForFocus(inField index: Int, of count: Int? = nil, in window: KeyWindow) async throws {
        try await wait("field \(index)", in: window) {
            let fields = fields(in: window)
            guard fields.indices.contains(index), fields.count == count ?? fields.count else { return false }
            return (window.firstResponder as? NSTextView)?.delegate === fields[index]
        }
    }

    /// Waits until the main button has the focus. SwiftUI draws it, so AppKit sees the
    /// focus in the view around everything.
    private func waitForFocusInButton(in window: KeyWindow) async throws {
        try await wait("button", in: window) { window.firstResponder === window.contentView }
    }

    private func wait(_ what: String, in window: KeyWindow, until condition: () -> Bool) async throws {
        do {
            try await mac.wait(until: condition)
        } catch {
            Issue.record("No \(what) on \(String(describing: flow.screen)), focus: \(String(describing: window.firstResponder))")
            throw error
        }
    }

    /// Types into the field at `index` as the keyboard does, once it has the focus.
    private func type(_ text: String, inField index: Int, in window: KeyWindow) async throws {
        try await waitForFocus(inField: index, in: window)
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.insertText(text, replacementRange: editor.selectedRange())
    }

    @Test func signingUpWithTheKeyboard() async throws {
        let closing = Closing()
        let window = try await open(.signUp, closing: closing)
        defer { window.close() }
        for (index, text) in ["Ada", "12 St James’s Square", "new password", "new password"].enumerated() {
            if index > 0 { try await window.press(.tab) }
            try await type(text, inField: index, in: window)
        }
        try await wait("typed password", in: window) { flow.repeatedPassword == "new password" }
        try await window.press(.return)
        try await wait("recovery key", in: window) { flow.screen == .recoveryKey }
        #expect(mac.client.typed == ["Ada", "12 St James’s Square", "new password"])
        try await waitForFocusInButton(in: window)
        try await window.press(.return)
        try await wait("confirmation", in: window) { flow.screen == .confirmation }
        for (index, position) in flow.wordPositions.enumerated() {
            if index > 0 { try await window.press(.tab) }
            try await type("word\(position)", inField: index, in: window)
        }
        try await wait("typed words", in: window) { flow.words == flow.wordPositions.map { "word\($0)" } }
        try await window.press(.return)
        try await wait("end", in: window) { flow.screen == .done(.signedUp) }
        try await waitForFocusInButton(in: window)
        try await window.press(.return)
        try await wait("closing", in: window) { closing.count == 1 }
        #expect(closing.questions.isEmpty)
        #expect(flow.screen == nil)
    }

    @Test func aFailureMovesTheFocusToItsField() async throws {
        let window = try await open(.signIn)
        defer { window.close() }
        try await window.press(.return)
        try await wait("failure", in: window) { flow.failedField == .password }
        try await type("secret", inField: 2, in: window)
        try await wait("typed password", in: window) { flow.password == "secret" }
    }

    @Test func turningOnTouchIDWithTheKeyboard() async throws {
        try await flow.account.signIn(name: "Ada", address: "address", password: "password")
        try await flow.account.turnOnLock(password: "password")
        let window = try await open(.turnOnTouchID)
        defer { window.close() }
        try await type("password", inField: 0, in: window)
        try await wait("typed password", in: window) { flow.password == "password" }
        try await window.press(.return)
        try await wait("end", in: window) { flow.screen == .done(.touchIDOn) }
        #expect(flow.account.isTouchIDOn)
    }

    @Test func closingAsksOnlyWhileARecoveryKeyWouldBeLost() async throws {
        let closing = Closing()
        let window = try await open(.signUp, closing: closing)
        defer { window.close() }
        func mayClose() throws -> Bool { try #require(window.delegate).windowShouldClose!(window) }
        try await mac.flow.account.startSignUp(name: "Ada", address: "address", password: "new password")
        #expect(try mayClose())
        #expect(closing.questions.isEmpty)

        flow.open(.signUp)
        flow.submit()
        await mac.waitUntilIdle()
        #expect(flow.screen == .recoveryKey)
        closing.answer = false
        #expect(try !mayClose())
        #expect(flow.recoveryWords.count == 24)
        closing.answer = true
        #expect(try mayClose())
        #expect(closing.questions.count == 2)
        #expect(flow.recoveryWords.isEmpty)
    }

    @Test func openingItAgainStartsInTheFirstField() async throws {
        let window = try await open(.signIn)
        defer { window.close() }
        try await type("Ada", inField: 0, in: window)
        try await wait("typed name", in: window) { flow.name == "Ada" }
        #expect(window.delegate!.windowShouldClose!(window))
        window.close()
        try await wait("empty window", in: window) { fields(in: window).isEmpty }
        flow.open(.signUp)
        try await window.showOffScreen()
        try await waitForFocus(inField: 0, of: 4, in: window)
        try await type("Grace", inField: 0, in: window)
        try await wait("typed name", in: window) { flow.name == "Grace" }
    }

    /// A slow server can answer while the user already types in another window.
    @Test func aNewScreenLeavesTheFocusInTheWindowInFront() async throws {
        struct Search: View {
            @State private var text = ""
            @FocusState private var isFocused: Bool
            var body: some View {
                TextField("Search", text: $text).focused($isFocused).onAppear { isFocused = true }
            }
        }
        let window = try await open(.signIn)
        defer { window.close() }
        // Only one can be open, and a closed one is behind the others too.
        window.close()
        let front = try await KeyWindow.open(Search(), width: 300, height: 100)
        defer { front.close() }
        try await waitForFocus(inField: 0, in: front)
        flow.change(to: .signUp)
        try await wait("new screen", in: window) { fields(in: window).count == 4 }
        // Long enough for the focus to move, if it does.
        try await window.settle()
        try await front.settle()
        #expect((front.firstResponder as? NSTextView)?.delegate === fields(in: front).first)
        #expect(window.firstResponder === window)

        front.close()
        try await window.showOffScreen()
        try await waitForFocus(inField: 0, of: 4, in: window)
    }

    @Test func escapeCancels() async throws {
        let closing = Closing()
        let window = try await open(.signIn, closing: closing)
        defer { window.close() }
        try await window.press(.escape)
        try await wait("closing", in: window) { closing.count == 1 }
        #expect(flow.screen == nil)
    }

    /// What a password manager and macOS see.
    @Test func onlyTheNameAndPasswordCanBeFilledIn() async throws {
        let window = try await open(.signUp)
        defer { window.close() }
        #expect(fields(in: window).map(\.contentType) == [.username, nil, .newPassword, .newPassword])
        #expect(fields(in: window).map { $0 is NSSecureTextField } == [false, false, true, true])
        flow.change(to: .signIn)
        try await waitForFocus(inField: 0, of: 3, in: window)
        #expect(fields(in: window).map(\.contentType) == [.username, nil, .password])
        let address = fields(in: window)[1]
        #expect(!address.isAutomaticTextCompletionEnabled)
        window.makeFirstResponder(address)
        let editor = try #require(window.firstResponder as? NSTextView)
        #expect(!editor.isAutomaticSpellingCorrectionEnabled)
        #expect(!editor.isAutomaticTextCompletionEnabled)
        #expect(editor.inlinePredictionType != .yes)
    }

    // MARK: The recovery key

    @Test func copyingHidesTheWordsFromClipboardManagers() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        RecoveryKeyOutput.copy(["one", "two"], to: pasteboard)
        let item = try #require(pasteboard.pasteboardItems?.first)
        #expect(pasteboard.pasteboardItems?.count == 1)
        #expect(item.string(forType: .string) == "one two")
        #expect(item.types.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")))
    }

    @Test func thePrintedPageHasEveryWordWithItsNumber() throws {
        let words = (1...24).map { "word\($0)" }
        let page = RecoveryKeyOutput.page(words, width: 451)
        let text = try #require(PDFDocument(data: page.dataWithPDF(inside: page.bounds))?.string)
        let printed = text.split(whereSeparator: \.isWhitespace).map(String.init)
        for (index, word) in words.enumerated() {
            let place = try #require(printed.firstIndex(of: word), "\(word)")
            #expect(printed[place - 1] == "\(index + 1)")
        }
        #expect(page.frame.height < 600)
    }
}
