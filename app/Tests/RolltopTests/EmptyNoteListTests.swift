import AppKit
import RolltopCore
@testable import Rolltop
import RolltopEditor
import RolltopNotes
@testable import RolltopTestSupport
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

    // MARK: Which lists have the button

    @Test func anEmptyVaultOffersANewNoteExceptInTheMailbox() {
        #expect(content(of: .allNotes) == .newNoteButton)
        #expect(content(of: .recentNotes) == .newNoteButton)
        #expect(content(of: .inbox) == nil)
        #expect(content(of: .drafts) == nil)
        #expect(content(of: .sent) == nil)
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
        try await wait { model.openNoteID != nil }
        let id = try #require(model.openNoteID)
        #expect(try vault.entry(id: id).parentId == folder)
        #expect(model.notes.map(\.id) == [id])
    }

    private func listWindow() async throws -> KeyWindow {
        try await KeyWindow.open(List(model: model), width: 600, height: 400)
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

    override var isKeyWindow: Bool { Self.current === self }
    override var isMainWindow: Bool { isKeyWindow }
    override var canBecomeKey: Bool { true }

    var middle: NSPoint { NSPoint(x: contentLayoutRect.midX, y: contentLayoutRect.midY) }

    /// The one that is open. Several would take the keyboard focus from each other.
    private static var current: KeyWindow?
    /// The tests that wait for that one to close, in order. They don't look again and again,
    /// because more than a hundred that did would keep the main thread busy for all others.
    private static var line: [CheckedContinuation<Void, Never>] = []
    /// Also true while the next one in the line hasn't come to its turn yet.
    private static var isTaken = false

    /// A window with `view`, off the screen. Close it at the end, or the next test waits
    /// for that.
    static func open(_ view: some View, width: CGFloat, height: CGFloat) async throws -> KeyWindow {
        let window = KeyWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        try await window.showOffScreen()
        window.contentView = NSHostingView(rootView: view)
        try await window.settle()
        return window
    }

    /// The window that the test opened this one from.
    private var opener: KeyWindow?

    /// Opens another window of the same test, in front of this one. `view` gets the keyboard at once.
    func openAnother(_ view: some View, width: CGFloat, height: CGFloat) -> KeyWindow {
        let window = KeyWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.opener = self
        window.hideFromUser()
        window.contentView = NSHostingView(rootView: view)
        window.orderBack(nil)
        window.comeToFront()
        return window
    }

    /// As a click does in a window that is behind another one.
    func comeToFront() {
        let last = Self.current
        guard last !== self else { return }
        Self.current = self
        if let last { NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: last) }
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: self)
    }

    override func makeKeyAndOrderFront(_ sender: Any?) { comeToFront() }

    /// Clicks do nothing in a window that isn't open at all. Waits until the other tests
    /// have closed theirs.
    func showOffScreen() async throws {
        if Self.isTaken { await withCheckedContinuation { Self.line.append($0) } }
        Self.isTaken = true
        Self.current = self
        hideFromUser()
        orderBack(nil)
        // It only pretends to be the key window, so nothing else says this.
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: self)
    }

    private func hideFromUser() {
        // macOS animates a window that closes, in a thread that waits for the screen. While the
        // screen is locked, it waits for good, and after 90 windows the process has no threads
        // left for Swift's tasks and the spelling checker.
        animationBehavior = .none
        alphaValue = 0
        ignoresMouseEvents = true
        setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
    }

    override func close() {
        if let opener {
            if Self.current === self { Self.current = opener }
        } else if Self.current === self {
            Self.current = nil
            if Self.line.isEmpty { Self.isTaken = false } else { Self.line.removeFirst().resume() }
        }
        super.close()
    }

    /// How often macOS's AutoFill watches `visible` in this window now.
    private var autoFillObservers = 0

    private nonisolated static func isAutoFill(_ observer: NSObject, _ keyPath: String) -> Bool {
        keyPath == "visible" && NSStringFromClass(Swift.type(of: observer)) == "SPSafariPlatformSupport"
    }

    override func addObserver(
        _ observer: NSObject, forKeyPath keyPath: String, options: NSKeyValueObservingOptions = [],
        context: UnsafeMutableRawPointer?
    ) {
        if Self.isAutoFill(observer, keyPath) { autoFillObservers += 1 }
        super.addObserver(observer, forKeyPath: keyPath, options: options, context: context)
    }

    /// AutoFill watches the window of a name or password field, and hears from another
    /// process when to begin. When tests go from field to field and window to window faster
    /// than that, it can stop watching a window that it doesn't watch, which throws. There
    /// is nothing to stop then, so that is ignored. Any other observer still throws.
    override func removeObserver(_ observer: NSObject, forKeyPath keyPath: String, context: UnsafeMutableRawPointer?) {
        if Self.isAutoFill(observer, keyPath) {
            guard autoFillObservers > 0 else { return }
            autoFillObservers -= 1
        }
        super.removeObserver(observer, forKeyPath: keyPath, context: context)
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
