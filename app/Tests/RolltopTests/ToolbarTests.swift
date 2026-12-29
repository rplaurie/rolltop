import AppKit
import RolltopCore
@testable import Rolltop
@testable import RolltopNotes
@testable import RolltopTestSupport
import SwiftUI
import Testing

/// The main window's toolbar, which keeps a place for the open note's buttons.
@MainActor
@Suite(.serialized) struct ToolbarTests {
    @Test(arguments: [true, false])
    func newNoteIsNeverPushedOut(hasSidebar: Bool) async throws {
        let directory = try TemporaryDirectory(), settings = SettingsDomain()
        let vault = try Vault.open(
            path: directory.url.appending(path: "vault.sqlite").path, key: Data(repeating: 1, count: 32)
        )
        let note = try vault.createNote(parentId: nil, title: "Note", body: "# Note")
        let model = NotesModel(vault: vault, defaults: settings.defaults)
        model.sidebar.isShown = hasSidebar
        let window = try await KeyWindow.open(
            MainWindow(
                model: model, settings: AppearanceSettings(defaults: settings.defaults, setAppearance: { _ in }),
                focusMode: FocusMode()
            ),
            width: 1000, height: 400
        )
        defer { window.close() }
        window.styleMask.insert(.resizable)

        func isVisible(_ label: String) -> Bool { window.toolbar?.items.contains { $0.label == label && $0.isVisible } == true }
        for width in [1000, 700, 680, 660, 600] {
            window.setContentSize(NSSize(width: width, height: 400))
            for _ in 0..<5 { try await window.settle() }
            #expect(isVisible("New Note"), "\(width) points wide")
        }
        window.setContentSize(NSSize(width: 1000, height: 400))
        model.openNote(note.id)
        for _ in 0..<5 { try await window.settle() }
        for label in ["Close Note", "Bold", "Enter Focus Mode", "New Note"] { #expect(isVisible(label), "\(label)") }
    }
}
