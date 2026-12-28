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
        try await waitForField(in: window)
        return window
    }

    private func fields(in window: NSWindow) -> [NSTextField] {
        func all(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return all(in: window.contentView!).compactMap { $0 as? NSTextField }.filter(\.isEditable)
    }

    /// Every screen that these tests open starts in a field.
    private func waitForField(in window: KeyWindow) async throws {
        for _ in 0..<200 where !(window.firstResponder is NSTextView) { try await Task.sleep(for: .milliseconds(10)) }
        try await window.settle()
    }

    /// Types into the field that has the focus, as the keyboard does.
    private func type(_ text: String, in window: KeyWindow) async throws {
        try await waitForField(in: window)
        let editor = try #require(window.firstResponder as? NSTextView, "\(String(describing: flow.screen)) \(text)")
        editor.insertText(text, replacementRange: editor.selectedRange())
        try await window.settle()
    }

    @Test func signingUpWithTheKeyboard() async throws {
        let closing = Closing()
        let window = try await open(.signUp, closing: closing)
        defer { window.close() }
        for text in ["Ada", "12 St James’s Square", "new password", "new password"] {
            try await type(text, in: window)
            if flow.repeatedPassword.isEmpty { try await window.press(.tab) }
        }
        try await window.press(.return)
        await mac.waitUntilIdle()
        #expect(mac.client.typed == ["Ada", "12 St James’s Square", "new password"])
        #expect(flow.screen == .recoveryKey)
        try await window.settle()
        try await window.press(.return)
        #expect(flow.screen == .confirmation)
        try await window.settle()
        for position in flow.wordPositions {
            try await type("word\(position)", in: window)
            if flow.words.last == "" { try await window.press(.tab) }
        }
        try await window.press(.return)
        await mac.waitUntilIdle()
        #expect(flow.screen == .done(.signedUp))
        try await window.settle()
        try await window.press(.return)
        #expect(closing.count == 1)
        #expect(closing.questions.isEmpty)
        #expect(flow.screen == nil)
    }

    @Test func aFailureMovesTheFocusToItsField() async throws {
        let window = try await open(.signIn)
        defer { window.close() }
        try await window.press(.return)
        #expect(flow.failedField == .password)
        try await type("secret", in: window)
        #expect(flow.password == "secret")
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
        try await type("Ada", in: window)
        #expect(window.delegate!.windowShouldClose!(window))
        window.close()
        try await window.settle()
        flow.open(.signUp)
        try await window.showOffScreen()
        try await window.settle()
        try await type("Grace", in: window)
        #expect(flow.name == "Grace")
    }

    @Test func escapeCancels() async throws {
        let closing = Closing()
        let window = try await open(.signIn, closing: closing)
        defer { window.close() }
        try await window.press(.escape)
        #expect(closing.count == 1)
        #expect(flow.screen == nil)
    }

    /// What a password manager and macOS see.
    @Test func onlyTheNameAndPasswordCanBeFilledIn() async throws {
        let window = try await open(.signUp)
        defer { window.close() }
        #expect(fields(in: window).map(\.contentType) == [.username, nil, .newPassword, .newPassword])
        #expect(fields(in: window).map { $0 is NSSecureTextField } == [false, false, true, true])
        flow.change(to: .signIn)
        try await window.settle()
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
