import AppKit
import RolltopNotes
import SwiftUI

/// The id of a note or folder being dragged. Only this app sees it. It isn't
/// offered as text or as a file, so dropping it in the editor or the Finder does
/// nothing.
enum DraggedEntry {
    static let type = NSPasteboard.PasteboardType("com.rolltop.entry")
    // The id is in the name of a second type. SwiftUI puts a provider's types on
    // the drag's pasteboard, but only empty data for them.
    private static let idPrefix = type.rawValue + ".id."

    static func provider(for id: UUID) -> NSItemProvider {
        let provider = NSItemProvider()
        for name in [type.rawValue, idPrefix + id.uuidString] {
            provider.registerDataRepresentation(forTypeIdentifier: name, visibility: .ownProcess) { completion in
                completion(Data(), nil)
                return nil
            }
        }
        return provider
    }

    /// The id on a drag's pasteboard, or nil if something else is being dragged.
    static func id(on pasteboard: NSPasteboard) -> UUID? {
        for type in pasteboard.types ?? [] where type.rawValue.hasPrefix(idPrefix) {
            return UUID(uuidString: String(type.rawValue.dropFirst(idPrefix.count)))
        }
        return nil
    }
}

extension View {
    /// Accepts notes and folders dropped on the rows of this list that are marked
    /// with `entryDropRow`.
    func entryDropArea(_ model: NotesModel, rows: EntryDropRows) -> some View {
        background(EntryDropArea(model: model, rows: rows))
    }

    /// Marks a row of the list. `folder` is where drops on it go, or nil for the
    /// top level.
    func entryDropRow(_ rows: EntryDropRows, folder: UUID?) -> some View {
        background(EntryDropRow(rows: rows, folder: folder))
    }
}

/// The rows of a list that take drops.
@MainActor
final class EntryDropRows {
    private let views = NSHashTable<EntryDropRowView>.weakObjects()

    func add(_ view: EntryDropRowView) { views.add(view) }

    /// The row at a point in the window's coordinates.
    func row(at point: NSPoint, in window: NSWindow?) -> EntryDropRowView? {
        views.allObjects.first { view in
            guard let window, view.window === window else { return false }
            let row = view.row
            // Only what shows of it, as the list may be scrolled.
            return row.visibleRect.contains(row.convert(point, from: nil))
        }
    }
}

/// This is AppKit's drag and drop, because SwiftUI's `onDrop` asks AppKit only
/// for drags of `public.data` and `public.item`. It never hears of a type that is
/// neither, like the one here, and doesn't say what is dragged until the drop.
/// There is one area for the whole list, because a view inside a row can't reach
/// the row's edges and indentation.
private struct EntryDropArea: NSViewRepresentable {
    let model: NotesModel
    let rows: EntryDropRows

    func makeNSView(context: Context) -> EntryDropView { EntryDropView(model: model, rows: rows) }

    func updateNSView(_ view: EntryDropView, context: Context) {}
}

private struct EntryDropRow: NSViewRepresentable {
    let rows: EntryDropRows
    let folder: UUID?

    func makeNSView(context: Context) -> EntryDropRowView {
        let view = EntryDropRowView(folder: folder)
        rows.add(view)
        return view
    }

    func updateNSView(_ view: EntryDropRowView, context: Context) { view.folder = folder }
}

/// Highlights the row under a dragged note or folder if it can move there, and
/// moves it when dropped. Opens a closed folder after a moment.
final class EntryDropView: NSView {
    /// How long a drag must stay over a closed folder to open it.
    static let openingDelay: Duration = .milliseconds(700)

    private let model: NotesModel
    private let rows: EntryDropRows
    private let scheduler: any Scheduler
    private var opening: (any ScheduledAction)?
    /// The row under the pointer, whether or not it can take the drop.
    private weak var hovered: EntryDropRowView?

    init(model: NotesModel, rows: EntryDropRows, scheduler: any Scheduler = TaskScheduler()) {
        self.model = model
        self.rows = rows
        self.scheduler = scheduler
        super.init(frame: .zero)
        registerForDraggedTypes([DraggedEntry.type])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used") }

    override func draggingEntered(_ drag: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(drag) }

    override func draggingUpdated(_ drag: any NSDraggingInfo) -> NSDragOperation {
        let id = DraggedEntry.id(on: drag.draggingPasteboard)
        let row = rows.row(at: drag.draggingLocation, in: window)
        if row !== hovered {
            leaveRow()
            hovered = row
            // The dragged folder can't go inside itself, so there's no use in opening it.
            if let folder = row?.folder, id != nil, id != folder { openLater(folder) }
        }
        guard let id, let row, model.canMove(id, to: row.folder) else {
            row?.isHighlighted = false
            return []
        }
        row.isHighlighted = true
        // SwiftUI allows a dragged note only to be copied, and a dragged folder only
        // to be moved. AppKit refuses a drop that answers with the other one.
        return drag.draggingSourceOperationMask.contains(.move) ? .move : .copy
    }

    override func draggingExited(_ drag: (any NSDraggingInfo)?) { leaveRow() }

    override func draggingEnded(_ drag: any NSDraggingInfo) { leaveRow() }

    override func performDragOperation(_ drag: any NSDraggingInfo) -> Bool {
        leaveRow()
        guard let id = DraggedEntry.id(on: drag.draggingPasteboard),
              let row = rows.row(at: drag.draggingLocation, in: window)
        else { return false }
        return model.move(id, to: row.folder)
    }

    private func openLater(_ folder: UUID) {
        opening = scheduler.schedule(after: Self.openingDelay) { [model] in model.expandedFolders.insert(folder) }
    }

    private func leaveRow() {
        opening?.cancel()
        opening = nil
        hovered?.isHighlighted = false
        hovered = nil
    }
}

/// Lies behind a row's content. Knows where drops on the row go, and draws the
/// row's highlight.
final class EntryDropRowView: NSView {
    var folder: UUID?
    private let highlight = CALayer()

    init(folder: UUID?) {
        self.folder = folder
        super.init(frame: .zero)
        wantsLayer = true
        highlight.cornerRadius = 8
        highlight.isHidden = true
        layer?.addSublayer(highlight)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used") }

    /// The whole row of the list, which is larger than this view.
    var row: NSView {
        var view = superview
        while let candidate = view, !(candidate is NSTableRowView) { view = candidate.superview }
        return view ?? self
    }

    var isHighlighted = false {
        didSet {
            guard isHighlighted != oldValue else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            effectiveAppearance.performAsCurrentDrawingAppearance {
                highlight.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.3).cgColor
            }
            // The same shape as the list's own selection.
            highlight.frame = convert(row.bounds.insetBy(dx: 10, dy: 0), from: row)
            highlight.isHidden = !isHighlighted
            CATransaction.commit()
        }
    }
}
