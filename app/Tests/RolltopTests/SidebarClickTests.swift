import AppKit
import RolltopCore
@testable import Rolltop
import RolltopEditor
import RolltopNotes
import SwiftUI
import Testing

// Tests with a process of their own need Swift 6.2.
#if compiler(>=6.2)
private let isScreenLocked =
    (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false

/// Clicks in the real window's sidebar while a note is open. Each test has a
/// process of its own, because running the app changes AppKit for good: undo
/// steps no longer end as other tests expect.
@Suite(.enabled(if: !isScreenLocked, "The screen is locked, so windows ignore clicks. Unlock it and run these again."))
struct SidebarClickTests {
    @Test func aClickOnTheSelectedRowClosesTheNote() async {
        await #expect(processExitsWith: .success) { try await SidebarClicks().aClickOnTheSelectedRowClosesTheNote() }
    }

    @Test func aClickOnAnotherRowClosesTheNoteAndShowsItsList() async {
        await #expect(processExitsWith: .success) { try await SidebarClicks().aClickOnAnotherRowClosesTheNoteAndShowsItsList() }
    }

    @Test func slowAndUnsteadyClicksCount() async {
        await #expect(processExitsWith: .success) { try await SidebarClicks().slowAndUnsteadyClicksCount() }
    }

    @Test func aNoteThatCannotBeSavedStaysOpen() async {
        await #expect(processExitsWith: .success) { try await SidebarClicks().aNoteThatCannotBeSavedStaysOpen() }
    }

    @Test func draggingAFolderKeepsTheNoteOpen() async {
        await #expect(processExitsWith: .success) { try await SidebarClicks().draggingAFolderKeepsTheNoteOpen() }
    }

    @Test func theTriangleKeepsTheNoteOpen() async {
        await #expect(processExitsWith: .success) { try await SidebarClicks().theTriangleKeepsTheNoteOpen() }
    }

    @Test func renamingKeepsTheNoteOpen() async {
        await #expect(processExitsWith: .success) { try await SidebarClicks().renamingKeepsTheNoteOpen() }
    }

    @Test func aClickInFocusModeAlsoLeavesIt() async {
        await #expect(processExitsWith: .success) { try await SidebarClicks().aClickInFocusModeAlsoLeavesIt() }
    }
}
#endif

/// The real window, outside the screen. The events go through the app's own event
/// queue and `NSApp.run`, as real ones do: whether other events come right after a
/// click has mattered. Only the window server's part is missing.
@MainActor
private final class SidebarClicks {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "rolltop-tests-\(UUID().uuidString)")
    private let defaultsName = "rolltop-tests-\(UUID().uuidString)"
    private let vault: Vault
    private let outer, inner, other: UUID
    private let model: NotesModel
    private let focusMode = FocusMode(scheduler: NeverScheduler())
    private let window: ClickableWindow

    init() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        vault = try Vault.open(path: directory.appending(path: "vault.sqlite").path, key: Data(repeating: 1, count: 32))
        outer = try vault.createFolder(parentId: nil, title: "A outer").id
        inner = try vault.createFolder(parentId: outer, title: "Inner").id
        other = try vault.createFolder(parentId: nil, title: "B other").id
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        model = NotesModel(vault: vault, defaults: defaults)
        model.expandedFolders = [outer]
        // With another policy, macOS sometimes makes this the active app when it launches.
        // What the user types then goes into the test's note.
        NSApplication.shared.setActivationPolicy(.prohibited)
        AppOverrides.install()
        window = ClickableWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 1000, height: 600),
            styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: MainWindow(model: model, settings: AppearanceSettings(defaults: defaults), focusMode: focusMode)
        )
        window.orderFrontRegardless()
        // These tests press no keys.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { _ in
            Issue.record("The test's window got a key press, probably from the user")
            return nil
        }
        // The app finishes launching, which takes the key window's status away.
        runApp(for: 0.1) {}
        try await waitFor("the sidebar's rows") { self.table?.numberOfRows == self.items.count }
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
        UserDefaults.standard.removePersistentDomain(forName: defaultsName)
    }

    // MARK: The window

    /// What the table's rows are for. Nil is a section's title.
    private var items: [SidebarItem?] {
        [nil, .allNotes, .recentNotes, .folder(outer), .folder(inner), .folder(other), nil, .inbox, .drafts, .sent]
    }

    private func views<V: NSView>(_ type: V.Type) -> [V] {
        func all(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return all(in: window.contentView!).compactMap { $0 as? V }
    }

    private var table: NSTableView? { views(NSTableView.self).first }

    private func waitFor(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            window.layoutIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for \(what)")
        throw CancellationError()
    }

    /// Selects `item`, and opens and changes a new note with the cursor in it.
    private func openNote(from item: SidebarItem) async throws -> UUID {
        let note = try vault.createNote(parentId: nil, title: "note", body: "note").id
        model.selectSidebar(item)
        model.openNote(note)
        model.edit(note, text: "changed")
        try await waitFor("the editor") { self.views(MarkdownTextView.self).count == 1 }
        window.makeFirstResponder(views(MarkdownTextView.self).first)
        try await waitFor("the selected row") {
            self.items.firstIndex(of: item) == self.table?.selectedRow
        }
        return note
    }

    // MARK: The mouse

    /// Where on a row to click.
    private enum Spot { case title, end, triangle }

    /// Presses and releases the button on a row, moving by `distance` meanwhile,
    /// and moves the mouse on at once.
    private func click(
        _ item: SidebarItem, at spot: Spot = .title, holding time: TimeInterval = 0.02, moving distance: CGFloat = 0
    ) async throws {
        let table = try #require(table)
        let row = try #require(items.firstIndex(of: item))
        let area: NSRect
        switch spot {
        case .title, .end: area = table.rect(ofRow: row)
        case .triangle:
            let view = try #require(table.rowView(atRow: row, makeIfNecessary: false))
            func buttons(in view: NSView) -> [NSView] { view.subviews.flatMap { ($0 is NSButton ? [$0] : []) + buttons(in: $0) } }
            let button = try #require(buttons(in: view).first)
            area = button.convert(button.bounds, to: table)
        }
        let x = switch spot {
        case .title: area.minX + 60
        case .end: area.maxX - 25
        case .triangle: area.midX
        }
        let start = table.convert(NSPoint(x: x, y: area.midY), to: nil)
        func event(_ type: NSEvent.EventType, _ offset: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: NSPoint(x: start.x + offset, y: start.y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: 1
            )!
        }
        runApp(for: time + 0.1) {
            // Otherwise the window takes the press only to become the key window.
            self.window.makeKey()
            NSApp.postEvent(event(.leftMouseDown, 0), atStart: false)
            // From timers, because the table follows the mouse in a loop of its own.
            if distance > 0 {
                for step in 1...3 {
                    after(time * Double(step) / 4) {
                        NSApp.postEvent(event(.leftMouseDragged, distance * CGFloat(step) / 3), atStart: false)
                    }
                }
            }
            after(time) {
                NSApp.postEvent(event(.leftMouseUp, distance), atStart: false)
                for step in 1...3 { NSApp.postEvent(event(.mouseMoved, distance + CGFloat(step)), atStart: false) }
            }
        }
        try await settle()
    }

    /// Lets what the app put on the main queue run.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(50)) }

    // MARK: Tests

    func aClickOnTheSelectedRowClosesTheNote() async throws {
        for item in items.compactMap({ $0 }) {
            let note = try await openNote(from: item)
            try await click(item)
            #expect(model.openNoteID == nil, "\(item)")
            #expect(model.sidebarSelection == item)
            #expect(try vault.note(id: note).body == "changed")
        }
    }

    func aClickOnAnotherRowClosesTheNoteAndShowsItsList() async throws {
        for item in items.compactMap({ $0 }) {
            let note = try await openNote(from: item == .allNotes ? .folder(other) : .allNotes)
            try await click(item)
            #expect(model.openNoteID == nil, "\(item)")
            #expect(model.sidebarSelection == item)
            #expect(try vault.note(id: note).body == "changed")
        }
    }

    func slowAndUnsteadyClicksCount() async throws {
        for item in [SidebarItem.folder(outer), .folder(other), .allNotes] {
            for (time, distance) in [(0.6, 0), (0.1, 2), (0.1, 4.5)] {
                _ = try await openNote(from: item)
                try await click(item, at: .end, holding: time, moving: distance)
                #expect(model.openNoteID == nil, "\(item), \(time) s, \(distance) pt")
            }
        }
    }

    func aNoteThatCannotBeSavedStaysOpen() async throws {
        let note = try await openNote(from: .folder(other))
        try vault.delete(id: note)
        for item in [SidebarItem.folder(other), .folder(outer)] {
            model.isLeavingBlocked = false
            try await click(item)
            #expect(model.openNoteID == note)
            #expect(model.text == "changed")
            #expect(model.saveFailure != nil)
            #expect(model.isLeavingBlocked)
            #expect(model.sidebarSelection == .folder(other))
            // Its alert would take the next click.
            model.isLeavingBlocked = false
            runApp(for: 0.5) {}
        }
    }

    func draggingAFolderKeepsTheNoteOpen() async throws {
        for item in [SidebarItem.folder(other), .folder(outer)] {
            let note = try await openNote(from: .folder(other))
            AppOverrides.dragCount = 0
            try await click(item, holding: 0.1, moving: 12)
            #expect(AppOverrides.dragCount == 1)
            #expect(model.openNoteID == note)
            #expect(model.sidebarSelection == .folder(other))
        }
    }

    func theTriangleKeepsTheNoteOpen() async throws {
        let note = try await openNote(from: .folder(outer))
        try await click(.folder(outer), at: .triangle, holding: 0.1)
        try await waitFor("the folder to close") { self.model.expandedFolders.isEmpty }
        #expect(model.openNoteID == note)
    }

    func renamingKeepsTheNoteOpen() async throws {
        let note = try await openNote(from: .folder(other))
        model.beginRenaming(other)
        try await waitFor("the name's field") { self.window.firstResponder is NSTextView && !(self.window.firstResponder is MarkdownTextView) }
        try await click(.folder(other))
        #expect(model.openNoteID == note)
        // On the row but beside its name.
        try await click(.folder(other), at: .end)
        #expect(model.openNoteID == note)
    }

    func aClickInFocusModeAlsoLeavesIt() async throws {
        for item in [SidebarItem.folder(other), .folder(outer)] {
            _ = try await openNote(from: .folder(other))
            focusMode.enter()
            try await waitFor("focus mode's start") { self.model.focusedPane == nil }
            // To the left edge, which brings the sidebar back.
            let bounds = CGRect(x: 0, y: 0, width: 1000, height: 600)
            let text = CGRect(x: 210, y: 0, width: 790, height: 550)
            focusMode.pointerMoved(to: CGPoint(x: 500, y: 300), window: bounds, text: text)
            focusMode.pointerMoved(to: CGPoint(x: 5, y: 300), window: bounds, text: text)
            #expect(!focusMode.hidesChrome)
            runApp(for: 0.4) {}
            try await click(item)
            #expect(model.openNoteID == nil)
            #expect(model.sidebarSelection == item)
            #expect(!focusMode.isOn)
        }
    }
}

// MARK: - Running the app

@MainActor
private func after(_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void) {
    let timer = Timer(timeInterval: delay, repeats: false) { _ in MainActor.assumeIsolated(action) }
    RunLoop.main.add(timer, forMode: .common)
}

/// Calls `start` and handles events as the running app does, for `time` and until it
/// has handled those posted by then, however busy the Mac is. What the app puts on the
/// main queue meanwhile waits for the next `await`.
@MainActor
private func runApp(for time: TimeInterval, _ start: @escaping @MainActor () -> Void) {
    var isDone = false
    RunLoop.main.perform {
        MainActor.assumeIsolated {
            // Marks the event that ends this.
            let end = 70
            let monitor = NSEvent.addLocalMonitorForEvents(matching: .applicationDefined) { event in
                if event.data1 == end { NSApp.stop(nil) }
                return event
            }
            after(0) {
                start()
                after(time) {
                    NSApp.postEvent(NSEvent.otherEvent(
                        with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                        windowNumber: 0, context: nil, subtype: 0, data1: end, data2: 0
                    )!, atStart: false)
                }
            }
            NSApp.run()
            monitor.map(NSEvent.removeMonitor)
            isDone = true
        }
    }
    // AppKit can stop the run loop it's called from. If that were the test
    // runner's, the tests would end here.
    while !isDone { CFRunLoopRunInMode(.defaultMode, 0.01, true) }
}

/// Takes clicks as the key window does, without taking the user's focus.
private final class ClickableWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
}

/// Changes to AppKit for the whole process.
@MainActor
private enum AppOverrides {
    /// How many drags views have started. They don't reach the screen.
    static var dragCount = 0

    static func install() {
        // An inactive app's windows ignore clicks, and activating this one would
        // take the user's focus.
        replace(#selector(getter: NSApplication.isActive), of: NSApplication.self, with: #selector(getter: NSApplication.isActiveForTests))
        replace(
            #selector(NSView.beginDraggingSession(with:event:source:)), of: NSView.self,
            with: #selector(NSView.countDraggingSession(with:event:source:))
        )
    }

    private static func replace(_ original: Selector, of type: AnyClass, with replacement: Selector) {
        let implementation = method_getImplementation(class_getInstanceMethod(type, replacement)!)
        method_setImplementation(class_getInstanceMethod(type, original)!, implementation)
    }
}

private extension NSApplication {
    @objc var isActiveForTests: Bool { true }
}

private extension NSView {
    @objc func countDraggingSession(with items: [NSDraggingItem], event: NSEvent, source: any NSDraggingSource) -> NSDraggingSession {
        AppOverrides.dragCount += 1
        return NSDraggingSession()
    }
}

private struct NeverScheduler: Scheduler {
    private struct Nothing: ScheduledAction { func cancel() {} }
    func schedule(after delay: Duration, _ action: @escaping @MainActor () -> Void) -> any ScheduledAction { Nothing() }
}
