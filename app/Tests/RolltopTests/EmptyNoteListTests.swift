import AppKit
import RolltopCore
@testable import Rolltop
import RolltopEditor
import RolltopNotes
import SwiftUI
import Testing

/// What the note list shows without notes. The button is clicked in the real
/// list, in a window that is off the screen.
@MainActor
@Suite final class EmptyNoteListTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "rolltop-tests-\(UUID().uuidString)")
    private let vault: Vault
    /// Made after a test has filled the vault.
    private lazy var model = NotesModel(vault: vault)

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        vault = try Vault.open(path: directory.appending(path: "vault.sqlite").path, key: Data(repeating: 1, count: 32))
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func content(of item: SidebarItem) -> EmptyNoteList? {
        model.selectSidebar(item)
        return EmptyNoteList(model)
    }

    private func isMessage(_ content: EmptyNoteList?) -> Bool {
        if case .message = content { return true }
        return false
    }

    // MARK: Which lists have the button

    @Test func anEmptyVaultOffersANewNoteExceptInTheMailbox() {
        #expect(content(of: .allNotes) == .newNoteButton)
        #expect(content(of: .recentNotes) == .newNoteButton)
        #expect(isMessage(content(of: .inbox)))
        #expect(isMessage(content(of: .sent)))
    }

    @Test func onlyAFolderWithoutNotesOffersOne() throws {
        let empty = try vault.createFolder(parentId: nil, title: "Empty").id
        let full = try vault.createFolder(parentId: nil, title: "Full").id
        _ = try vault.createNote(parentId: full, title: "note", body: "note")
        #expect(content(of: .folder(empty)) == .newNoteButton)
        #expect(content(of: .folder(full)) == nil)
        #expect(content(of: .allNotes) == nil)
        #expect(content(of: .recentNotes) == nil)
    }

    @Test func aSearchWithoutMatchesKeepsItsMessage() throws {
        let folder = try vault.createFolder(parentId: nil, title: "Empty").id
        model.selectSidebar(.folder(folder))
        model.searchText = "zebra"
        #expect(EmptyNoteList(model) == .message(headline: "No matches", hint: "No note contains “zebra”."))
        model.searchText = " "
        #expect(EmptyNoteList(model) == .newNoteButton)
    }

    // MARK: Using the button

    @Test func aClickCreatesANoteInTheSelectedFolder() async throws {
        let folder = try vault.createFolder(parentId: nil, title: "Empty").id
        model.selectSidebar(.folder(folder))
        let window = try await listWindow()
        defer { window.close() }
        // Beside the button first.
        try await window.click(at: NSPoint(x: 60, y: window.middle.y))
        #expect(model.openNoteID == nil)
        try await window.click(at: window.middle)
        try await expectNewNote(in: folder)
    }

    @Test func aClickInAllNotesCreatesANoteAtTheTopLevel() async throws {
        let window = try await listWindow()
        defer { window.close() }
        try await window.click(at: window.middle)
        try await expectNewNote(in: nil)
    }

    @Test(arguments: [KeyWindow.Key.space, .return])
    func theKeyboardReachesTheButton(key: KeyWindow.Key) async throws {
        let folder = try vault.createFolder(parentId: nil, title: "Empty").id
        model.selectSidebar(.folder(folder))
        let window = try await listWindow()
        defer { window.close() }
        try await window.press(.tab)
        try await window.press(key)
        try await expectNewNote(in: folder)
    }

    private func expectNewNote(in folder: UUID?) async throws {
        for _ in 0..<200 where model.openNoteID == nil { try await Task.sleep(for: .milliseconds(10)) }
        let id = try #require(model.openNoteID)
        #expect(try vault.entry(id: id).parentId == folder)
        #expect(model.notes.map(\.id) == [id])
    }

    private func listWindow() async throws -> KeyWindow {
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: List(model: model))
        try await window.showOffScreen()
        try await window.settle()
        return window
    }

    private struct List: View {
        let model: NotesModel
        @FocusState private var pane: Pane?
        var body: some View {
            NoteListView(model: model, style: .standard, focusedPane: $pane)
                .onAppear { pane = .noteList }
        }
    }
}

/// Takes events as if it were in front: SwiftUI ignores them in other windows.
final class KeyWindow: NSWindow {
    /// A key by its character.
    enum Key: String {
        case tab = "\t", space = " ", `return` = "\r", escape = "\u{1B}"

        var code: UInt16 {
            switch self {
            case .tab: 48
            case .space: 49
            case .return: 36
            case .escape: 53
            }
        }
    }

    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }

    var middle: NSPoint { NSPoint(x: contentLayoutRect.midX, y: contentLayoutRect.midY) }

    /// The one that is open. Several would take the keyboard focus from each other.
    private static var shown: KeyWindow?

    /// Clicks do nothing in a window that isn't open at all. Waits until the other tests
    /// have closed theirs, so close it at the end.
    func showOffScreen() async throws {
        while Self.shown != nil { try await Task.sleep(for: .milliseconds(10)) }
        Self.shown = self
        alphaValue = 0
        ignoresMouseEvents = true
        setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        orderBack(nil)
    }

    override func close() {
        if Self.shown === self { Self.shown = nil }
        super.close()
    }

    override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }

    func settle() async throws {
        for _ in 0..<10 {
            layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func click(at point: NSPoint) async throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            sendEvent(try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
            try await settle()
        }
    }

    func press(_ key: Key) async throws {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            sendEvent(try #require(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: windowNumber, context: nil, characters: key.rawValue,
                charactersIgnoringModifiers: key.rawValue, isARepeat: false, keyCode: key.code
            )))
            try await settle()
        }
    }
}
