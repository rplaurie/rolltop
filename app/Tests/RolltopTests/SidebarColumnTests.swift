import AppKit
import RolltopCore
@testable import Rolltop
import RolltopEditor
@testable import RolltopNotes
import SwiftUI
import Testing

/// The sidebar in the real window's contents, in a window that is off the screen.
@MainActor
@Suite(.serialized) final class SidebarColumnTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "rolltop-tests-\(UUID().uuidString)")
    private let defaultsName = "rolltop-tests-\(UUID().uuidString)"
    private let vault: Vault
    private let model: NotesModel
    private let settings: AppearanceSettings

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        vault = try Vault.open(path: directory.appending(path: "vault.sqlite").path, key: Data(repeating: 1, count: 32))
        for number in 10..<40 { _ = try vault.createFolder(parentId: nil, title: "Folder \(number)") }
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        model = NotesModel(vault: vault, defaults: defaults)
        settings = AppearanceSettings(defaults: defaults, setAppearance: { _ in })
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
        UserDefaults.standard.removePersistentDomain(forName: defaultsName)
    }

    private func open(width: CGFloat = 1000) async throws -> KeyWindow {
        let window = try await KeyWindow.open(
            MainWindow(model: model, settings: settings, focusMode: FocusMode()), width: width, height: 600
        )
        // As the app's window is.
        window.styleMask.insert([.fullSizeContentView, .resizable])
        window.setContentSize(NSSize(width: width, height: 600))
        try await settle(window)
        return window
    }

    /// Longer than the sidebar takes to hide or show.
    private func settle(_ window: KeyWindow) async throws {
        for _ in 0..<4 { try await window.settle() }
    }

    private func views<V: NSView>(_ type: V.Type, in window: NSWindow) -> [V] {
        func all(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return all(in: window.contentView!.superview!).compactMap { $0 as? V }
    }

    /// Where the sidebar's list is in the window.
    private func list(in window: NSWindow) throws -> NSRect {
        let scrollView = try #require(views(NSTableView.self, in: window).first { $0.numberOfRows > 30 }?.enclosingScrollView)
        return scrollView.convert(scrollView.bounds, to: nil)
    }

    private func drag(_ window: KeyWindow, from start: CGFloat, to end: CGFloat) async throws {
        for (type, x) in [
            (NSEvent.EventType.leftMouseDown, start), (.leftMouseDragged, (start + end) / 2), (.leftMouseDragged, end), (.leftMouseUp, end),
        ] {
            window.sendEvent(try #require(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: 250), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
            try await window.settle()
        }
        try await settle(window)
    }

    @Test func isAttachedToTheWindow() async throws {
        let window = try await open()
        defer { window.close() }
        let list = try list(in: window)
        #expect(list.minX == 0)
        #expect(list.minY == 0)
        #expect(list.width == SidebarState.standardWidth)
        // macOS draws a floating card only for the columns of its own split views.
        #expect(views(NSSplitView.self, in: window).isEmpty)
    }

    @Test func draggingTheEdgeResizesAndHidesIt() async throws {
        let window = try await open()
        defer { window.close() }
        try await drag(window, from: 208, to: 268)
        #expect(model.sidebar.width == 270)
        #expect(try list(in: window).width == 270)
        try await drag(window, from: 268, to: 600)
        #expect(model.sidebar.width == 340)
        try await drag(window, from: 338, to: 130)
        #expect(model.sidebar.width == 170)
        #expect(model.sidebar.isShown)
        try await drag(window, from: 168, to: 20)
        #expect(!model.sidebar.isShown)
        #expect(try list(in: window).maxX <= 0)
        // Its edge is gone too: there is nothing to drag in the main pane.
        try await drag(window, from: 168, to: 250)
        #expect(!model.sidebar.isShown)
    }

    @Test func leavesTheMainPaneItsRoom() async throws {
        model.sidebar.resize(to: 340)
        let window = try await open(width: 620)
        defer { window.close() }
        #expect(try list(in: window).width == 239)
        // It gets its width back in a wider window.
        #expect(model.sidebar.width == 340)
    }

    @Test func namingAFolderShowsItAndScrollsThere() async throws {
        let window = try await open()
        defer { window.close() }
        model.sidebar.isShown = false
        try await settle(window)
        #expect(try list(in: window).maxX <= 0)

        model.createFolder(in: nil)
        try await settle(window)
        #expect(model.sidebar.isShown)
        #expect(try list(in: window).minX == 0)
        let id = try #require(model.renamingID)
        #expect(model.folders.contains { $0.id == id })
        let field = try #require(window.firstResponder as? NSTextView)
        #expect(window.contentLayoutRect.contains(field.convert(field.bounds, to: nil)))
    }

    @Test func searchingShowsItWithTheCursorInTheField() async throws {
        let window = try await open()
        defer { window.close() }
        model.sidebar.isShown = false
        try await settle(window)
        #expect(model.focusedPane == .noteList)

        model.focusSearch()
        try await settle(window)
        #expect(model.sidebar.isShown)
        #expect(model.focusedPane == .search)
        let field = try #require(window.firstResponder as? NSTextView)
        field.insertText("zebra", replacementRange: field.selectedRange())
        try await window.settle()
        #expect(model.searchText == "zebra")
        try await window.press(.escape)
        #expect(model.searchText == "")
    }

    @Test func hidingItMovesTheKeyboardFocusToTheNotes() async throws {
        let window = try await open()
        defer { window.close() }
        model.focusSearch()
        try await settle(window)
        #expect(model.focusedPane == .search)
        model.sidebar.isShown = false
        try await settle(window)
        #expect(model.focusedPane == .noteList)
    }

    @Test func theToolbarsButtonsFollowItsEdge() async throws {
        let note = try vault.createNote(parentId: nil, title: "note", body: "note").id
        model.openNote(note)
        let window = try await open()
        defer { window.close() }
        /// Where the toolbar's buttons begin and end.
        func items() -> [NSRect] {
            views(NSView.self, in: window).filter { $0.className == "NSToolbarItemViewer" }
                .map { $0.convert($0.bounds, to: nil) }.sorted { $0.minX < $1.minX }
        }
        for width in [CGFloat(210), 300, 170] {
            model.sidebar.resize(to: width)
            try await settle(window)
            let items = items()
            try #require(items.count > 2)
            #expect(abs(items[0].maxX - width) < 12, "\(items[0]) at \(width)")
        }
        model.sidebar.isShown = false
        try await settle(window)
        #expect(items()[0].maxX < 170)
    }
}
