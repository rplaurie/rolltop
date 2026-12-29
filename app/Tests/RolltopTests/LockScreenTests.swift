import AppKit
@testable import Rolltop
import RolltopCore
@testable import RolltopEditor
@testable import RolltopNotes
@testable import RolltopTestSupport
import SwiftUI
import Testing

/// The main window with the local lock on, off the screen.
@MainActor
@Suite struct LockScreenTests {
    private let mac: TestMac
    private let settingsDomain = SettingsDomain()
    private let settings: AppearanceSettings

    init() async throws {
        mac = try TestMac()
        settings = AppearanceSettings(defaults: settingsDomain.defaults, setAppearance: { _ in })
        try mac.write("A secret note")
        try await mac.flow.account.signIn(name: "Ada", address: "12 St James’s Square", password: "password")
        try await mac.flow.account.turnOnLock(password: "password")
    }

    private func open() async throws -> KeyWindow {
        let root = RootView(
            app: mac.app, settings: settings, focusMode: FocusMode(),
            syncStatus: SyncStatusView(sync: mac.sync, account: mac.flow), account: mac.flow,
            letters: LetterParts(letters: mac.letters, composer: mac.composer, account: mac.flow)
        )
        return try await KeyWindow.open(root, width: 900, height: 600)
    }

    private func fields(in window: NSWindow) -> [NSTextField] {
        func all(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return all(in: window.contentView!).compactMap { $0 as? NSTextField }.filter(\.isEditable)
    }

    private func type(_ text: String, in window: KeyWindow) async throws {
        for _ in 0..<200 where !(window.firstResponder is NSTextView) { try await Task.sleep(for: .milliseconds(10)) }
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.insertText(text, replacementRange: editor.selectedRange())
        try await window.settle()
    }

    @Test func lockingAndUnlockingWithTheKeyboard() async throws {
        let window = try await open()
        defer { window.close() }
        // macOS mustn't save what the window shows.
        #expect(!window.isRestorable)
        #expect(!fields(in: window).contains { $0 is NSSecureTextField })

        try mac.flow.account.lockNow()
        try await window.settle()
        // Only the password, which a password manager can fill in.
        #expect(fields(in: window).map(\.contentType) == [.password])
        #expect(fields(in: window).allSatisfy { $0 is NSSecureTextField })

        try await type("wrong", in: window)
        try await window.press(.return)
        await mac.waitUntilUnlocked(orFor: .milliseconds(300))
        #expect(mac.app.lockedName == "Ada")
        #expect(fields(in: window).first?.stringValue == "")

        // The focus is back in the field.
        try await type("password", in: window)
        try await window.press(.return)
        await mac.waitUntilUnlocked(orFor: .seconds(10))
        #expect(mac.app.notes?.notes.map(\.title) == ["A secret note"])
        try await window.settle()
        #expect(!fields(in: window).contains { $0 is NSSecureTextField })
    }

    @Test func theSpellingCheckerLetsGoOfTheOpenNote() async throws {
        let window = try await open()
        defer { window.close() }
        let notes = try #require(mac.app.notes)
        notes.openNote(try #require(notes.notes.first).id)
        func editor(in view: NSView) -> MarkdownTextView? {
            view as? MarkdownTextView ?? view.subviews.lazy.compactMap { editor(in: $0) }.first
        }
        try await mac.wait { editor(in: window.contentView!) != nil }
        let checker = NSSpellChecker.shared
        let tag = try #require(editor(in: window.contentView!)).spellCheckerDocumentTag
        checker.setIgnoredWords(["secret"], inSpellDocumentWithTag: tag)
        #expect(checker.ignoredWords(inSpellDocumentWithTag: tag) == ["secret"])
        try mac.flow.account.lockNow()
        try await mac.wait { checker.ignoredWords(inSpellDocumentWithTag: tag)?.isEmpty != false }
    }

    /// The button comes after Unlock. A failure leads back to the password field.
    @Test func unlockingWithTouchID() async throws {
        try await mac.flow.account.turnOnTouchID(password: "password")
        try mac.flow.account.lockNow()
        let window = try await open()
        defer { window.close() }
        try await mac.wait { mac.flow.account.canUnlockWithTouchID }
        try await window.settle()
        mac.enclave.error = .notRecognized
        for prompts in 1...2 {
            try await type("", in: window)
            #expect(mac.enclave.prompts == prompts - 1)
            for _ in 0..<2 { try await window.press(.tab) }
            try await window.press(.space)
            try await mac.wait { mac.enclave.prompts == prompts }
            try await window.settle()
            mac.enclave.error = nil
        }
        await mac.waitUntilUnlocked(orFor: .seconds(10))
        #expect(mac.app.notes?.notes.map(\.title) == ["A secret note"])
    }

    @Test func otherWindowsCloseWhenTheNotesLock() async throws {
        let window = try await KeyWindow.open(Text("A letter").closesWhenLocked(mac.app), width: 200, height: 100)
        defer { window.close() }
        #expect(window.isVisible)
        try mac.flow.account.lockNow()
        try await mac.wait { !window.isVisible }
    }

    @Test func theWindowMayBeRestoredWithoutTheLock() async throws {
        try await mac.flow.account.turnOffLock(password: "password")
        let window = try await open()
        defer { window.close() }
        #expect(window.isRestorable)
        try await mac.flow.account.turnOnLock(password: "password")
        try await window.settle()
        #expect(!window.isRestorable)
    }
}

extension TestMac {
    fileprivate func waitUntilUnlocked(orFor limit: Duration) async {
        let start = ContinuousClock.now
        while app.notes == nil, ContinuousClock.now - start < limit { try? await Task.sleep(for: .milliseconds(5)) }
    }
}
