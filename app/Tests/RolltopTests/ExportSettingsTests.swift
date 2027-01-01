import AppKit
import Foundation
@testable import Rolltop
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import SwiftUI
import Testing

/// The export's part of Settings, off the screen. The warning and the save panel are answered
/// by the tests.
@MainActor
@Suite final class ExportSettingsTests {
    private let mac: TestMac
    private let directory: TemporaryDirectory
    private let model: ExportModel
    private var questions: [String] = []
    private var shown: [URL] = []
    private var file: URL { directory.url.appending(path: "export.zip") }

    init() throws {
        mac = try TestMac()
        directory = try TemporaryDirectory()
        model = ExportModel(app: mac.app, composers: mac.composers)
        try mac.write("A note")
    }

    private func open(confirms: Bool = true, choosesFile: Bool = true) async throws -> KeyWindow {
        let view = ExportSettings(
            model: model,
            confirm: { [unowned self] in
                questions.append("warning")
                return confirms
            },
            chooseFile: { [unowned self] in
                questions.append("file")
                return choosesFile ? file : nil
            },
            showInFinder: { [unowned self] in shown.append($0) }
        )
        return try await KeyWindow.open(view.frame(width: 300, height: 160, alignment: .bottomLeading).padding(20), width: 340, height: 200)
    }

    /// Clicks the first button, which is at the bottom left.
    private func pressButton(in window: KeyWindow) async throws { try await window.click(at: NSPoint(x: 50, y: 30)) }

    @Test func theWarningComesFirst() async throws {
        let window = try await open()
        defer { window.close() }
        try await pressButton(in: window)
        try await mac.wait { model.state == .finished(ExportSummary(notes: 1), file) }
        #expect(questions == ["warning", "file"])
        #expect(FileManager.default.fileExists(atPath: file.path))
        try await window.settle()
        try await pressButton(in: window)
        #expect(shown == [file])
    }

    @Test(arguments: [(false, true, ["warning"]), (true, false, ["warning", "file"])])
    func sayingNoExportsNothing(confirms: Bool, choosesFile: Bool, asked: [String]) async throws {
        let window = try await open(confirms: confirms, choosesFile: choosesFile)
        defer { window.close() }
        try await pressButton(in: window)
        #expect(questions == asked)
        #expect(model.state == .idle)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func lockedNotesHaveNoButton() async throws {
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
        try await mac.flow.account.turnOnLock(password: "password")
        try mac.flow.account.lockNow()
        let window = try await open()
        defer { window.close() }
        try await pressButton(in: window)
        #expect(questions.isEmpty)
    }

    @Test func theWarningSaysWhatMatters() {
        let alert = exportWarning()
        #expect(alert.messageText == "The exported file isn’t encrypted")
        #expect(alert.informativeText.contains("Anyone who gets the file can read all your notes, letters and drafts."))
        #expect(alert.informativeText.contains("an account that was signed out of on this Mac"))
        #expect(alert.buttons.map(\.title) == ["Export…", "Cancel"])
    }

    @Test func whatWasExported() {
        let file = URL(filePath: "/a/b.zip")
        func text(_ notes: Int, _ letters: Int, _ unreadable: Int = 0) -> String {
            ExportSettings.text(for: ExportSummary(notes: notes, letters: letters, unreadable: unreadable), file: file)
        }
        #expect(text(1, 0) == "Exported 1 note to “b.zip”. The file isn’t encrypted.")
        #expect(text(2, 1) == "Exported 2 notes and 1 letter to “b.zip”. The file isn’t encrypted.")
        #expect(text(0, 2, 1).hasSuffix("1 damaged item couldn’t be read and isn’t in it."))
    }
}
