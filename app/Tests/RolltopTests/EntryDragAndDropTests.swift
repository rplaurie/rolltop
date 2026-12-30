import AppKit
import RolltopCore
@testable import Rolltop
@testable import RolltopNotes
@testable import RolltopTestSupport
import SwiftUI
import Testing

/// Drives the drop area of the real sidebar, in a window that is never shown.
/// AppKit's own part, following the mouse and choosing the view to ask, isn't
/// covered.
@MainActor
@Suite final class EntryDragAndDropTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "rolltop-tests-\(UUID().uuidString)")
    private let vault: Vault
    private let outer, inner, other, note: UUID
    private let model: NotesModel
    private let window: NSWindow

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        vault = try Vault.open(path: directory.appending(path: "vault.sqlite").path, key: Data(repeating: 1, count: 32))
        outer = try vault.createFolder(parentId: nil, title: "A outer").id
        inner = try vault.createFolder(parentId: outer, title: "Inner").id
        other = try vault.createFolder(parentId: nil, title: "B other").id
        note = try vault.createNote(parentId: nil, title: "note", body: "note").id
        model = NotesModel(vault: vault)
        model.expandedFolders = [outer]
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Sidebar(model: model))
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private struct Sidebar: View {
        let model: NotesModel
        @FocusState private var pane: Pane?
        var body: some View { SidebarView(model: model, focusedPane: $pane) }
    }

    // MARK: Finding views

    private func views<V: NSView>(_ type: V.Type) -> [V] {
        func all(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return all(in: window.contentView!).compactMap { $0 as? V }
    }

    /// The rows that take drops, once the sidebar shows `count` of them.
    private func rows(_ count: Int) async throws -> [EntryDropRowView] {
        for _ in 0..<2000 {
            window.layoutIfNeeded()
            let rows = views(EntryDropRowView.self)
            if rows.count == count, rows.allSatisfy({ $0.row is NSTableRowView && !$0.row.visibleRect.isEmpty }) { return rows }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("The sidebar has \(views(EntryDropRowView.self).count) rows for drops, not \(count)")
        throw CancellationError()
    }

    private func area() throws -> EntryDropView { try #require(views(EntryDropView.self).first) }

    /// A drag of `id`, over the row for `folder`, at its left edge.
    private func drag(_ id: UUID, over folder: UUID?, in rows: [EntryDropRowView], allowing mask: NSDragOperation = .move) throws -> FakeDrag {
        let row = try #require(rows.first { $0.folder == folder }).row
        let point = row.convert(NSPoint(x: row.bounds.minX + 2, y: row.bounds.midY), to: nil)
        return FakeDrag(DraggedEntry.provider(for: id).registeredTypeIdentifiers, at: point, allowing: mask)
    }

    // MARK: Tests

    @Test func theDraggedTypeIsOneTheSidebarAsksFor() async throws {
        _ = try await rows(4)
        let dragged = Set(DraggedEntry.provider(for: note).registeredTypeIdentifiers)
        let accepted = Set(try area().registeredDraggedTypes.map(\.rawValue))
        #expect(!dragged.isDisjoint(with: accepted))
    }

    @Test func readsTheIDOnlyFromItsOwnDrags() {
        func id(_ types: [String]) -> UUID? {
            // Its pasteboard goes away with it.
            withExtendedLifetime(FakeDrag(types)) { DraggedEntry.id(on: $0.draggingPasteboard) }
        }
        #expect(id(DraggedEntry.provider(for: note).registeredTypeIdentifiers) == note)
        #expect(id(["public.utf8-plain-text"]) == nil)
        #expect(id([DraggedEntry.type.rawValue]) == nil)
    }

    @Test func movesAFolderIntoAnotherAndToTheTop() async throws {
        let rows = try await rows(4)
        let area = try area()
        model.selectSidebar(.folder(other))

        let down = try drag(other, over: inner, in: rows)
        #expect(area.draggingEntered(down) == .move)
        #expect(rows.filter(\.isHighlighted).map(\.folder) == [inner])
        #expect(area.performDragOperation(down))
        #expect(rows.filter(\.isHighlighted).isEmpty)
        #expect(try vault.entry(id: other).parentId == inner)
        #expect(model.sidebarSelection == .folder(other))
        #expect(model.expandedFolders == [outer, inner])

        let up = try drag(other, over: nil, in: try await self.rows(4))
        #expect(area.draggingEntered(up) == .move)
        #expect(area.performDragOperation(up))
        #expect(try vault.entry(id: other).parentId == nil)
        #expect(model.sidebarSelection == .folder(other))
    }

    /// SwiftUI allows a dragged note only to be copied.
    @Test func movesANoteWithTheOperationItsDragAllows() async throws {
        let rows = try await rows(4)
        let drag = try drag(note, over: inner, in: rows, allowing: .copy)
        #expect(try area().draggingEntered(drag) == .copy)
        #expect(try area().performDragOperation(drag))
        #expect(try vault.entry(id: note).parentId == inner)
    }

    @Test func movesADraftToAFolderAndToAllNotes() async throws {
        let ids = try (0..<2).map { _ in
            try vault.saveDraft(id: nil, loadedBody: "", title: "", body: "# \n\nBen", answers: nil).entry.id
        }
        model.mailbox.reloadDrafts()
        model.selectSidebar(.drafts)
        let rows = try await rows(4)
        for (id, folder) in [(ids[0], inner), (ids[1], nil)] {
            let drag = try drag(id, over: folder, in: rows, allowing: .copy)
            #expect(try area().draggingEntered(drag) == .copy)
            #expect(try area().performDragOperation(drag))
            #expect(try vault.entry(id: id).parentId == folder)
            #expect(try vault.note(id: id).body == "# Untitled Letter\n\nBen")
        }
        #expect(try vault.drafts().isEmpty)
    }

    @Test func refusesDropsThatWouldChangeNothingOrLoop() async throws {
        let rows = try await rows(4)
        let area = try area()
        for (id, target) in [(outer, outer), (outer, inner), (inner, outer), (outer, nil), (note, nil)] {
            let drag = try drag(id, over: target, in: rows)
            #expect(area.draggingEntered(drag) == [])
            #expect(rows.filter(\.isHighlighted).isEmpty)
            #expect(!area.performDragOperation(drag))
            area.draggingExited(drag)
        }
        #expect(model.errorMessage == nil)
    }

    @Test func theHighlightFollowsTheDrag() async throws {
        let rows = try await rows(4)
        let area = try area()
        #expect(area.draggingEntered(try drag(other, over: outer, in: rows)) == .move)
        #expect(rows.filter(\.isHighlighted).map(\.folder) == [outer])
        #expect(area.draggingUpdated(try drag(other, over: inner, in: rows)) == .move)
        #expect(rows.filter(\.isHighlighted).map(\.folder) == [inner])
        #expect(area.draggingUpdated(try drag(other, over: other, in: rows)) == [])
        #expect(rows.filter(\.isHighlighted).isEmpty)
        _ = area.draggingUpdated(try drag(other, over: outer, in: rows))
        area.draggingExited(nil)
        #expect(rows.filter(\.isHighlighted).isEmpty)
    }

    @Test func aDragThatStaysOpensAClosedFolder() async throws {
        model.expandedFolders = []
        let rows = try await rows(3)
        let shared = EntryDropRows()
        rows.forEach(shared.add)
        let scheduler = ManualScheduler()
        let area = EntryDropView(model: model, rows: shared, scheduler: scheduler)
        window.contentView?.addSubview(area)

        // Moves on too soon.
        _ = area.draggingEntered(try drag(note, over: outer, in: rows))
        _ = area.draggingUpdated(try drag(note, over: nil, in: rows))
        scheduler.runAll()
        #expect(model.expandedFolders.isEmpty)
        // The dragged folder itself stays closed.
        _ = area.draggingUpdated(try drag(outer, over: outer, in: rows))
        scheduler.runAll()
        #expect(model.expandedFolders.isEmpty)
        area.draggingExited(nil)

        _ = area.draggingEntered(try drag(note, over: outer, in: rows))
        _ = area.draggingUpdated(try drag(note, over: outer, in: rows))
        #expect(model.expandedFolders.isEmpty)
        scheduler.runAll()
        #expect(model.expandedFolders == [outer])
        // Its subfolder is now a row that takes the drop.
        _ = try await self.rows(4)
    }
}

/// Runs what is scheduled only when told to.
@MainActor
private final class ManualScheduler: Scheduler {
    private final class Scheduled: ScheduledAction {
        var action: (@MainActor () -> Void)?
        init(_ action: @escaping @MainActor () -> Void) { self.action = action }
        func cancel() { action = nil }
    }

    private var scheduled: [Scheduled] = []

    func schedule(after delay: Duration, _ action: @escaping @MainActor () -> Void) -> any ScheduledAction {
        let item = Scheduled(action)
        scheduled.append(item)
        return item
    }

    func runAll() {
        let due = scheduled
        scheduled = []
        due.forEach { $0.action?() }
    }
}

/// A drag with the given types on a pasteboard of its own.
private final class FakeDrag: NSObject, NSDraggingInfo {
    nonisolated(unsafe) let draggingPasteboard = NSPasteboard.withUniqueName()
    let draggingLocation: NSPoint
    let draggingSourceOperationMask: NSDragOperation

    @MainActor init(_ types: [String], at point: NSPoint = .zero, allowing mask: NSDragOperation = .move) {
        draggingLocation = point
        draggingSourceOperationMask = mask
        super.init()
        // Empty data, as SwiftUI does.
        draggingPasteboard.declareTypes(types.map { NSPasteboard.PasteboardType($0) }, owner: nil)
        for type in types { draggingPasteboard.setData(Data(), forType: .init(type)) }
    }

    deinit { draggingPasteboard.releaseGlobally() }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(
        options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}
