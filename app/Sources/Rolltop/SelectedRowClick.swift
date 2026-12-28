import AppKit
import SwiftUI

extension View {
    /// Calls `action` after a click on the row that is already selected in this
    /// list, which SwiftUI doesn't report. A gesture on the rows would keep the
    /// list from selecting and dragging them. Presses that `isIgnored` when they
    /// start don't count.
    func onClickOfSelectedRow(isIgnored: Bool, perform action: @escaping @MainActor () -> Void) -> some View {
        modifier(SelectedRowClick(isIgnored: isIgnored, action: action))
    }
}

private struct SelectedRowClick: ViewModifier {
    let isIgnored: Bool
    let action: @MainActor () -> Void
    @State private var target = TableClickTarget()

    func body(content: Content) -> some View {
        content.background(EventMonitor(events: .leftMouseDown) { press in
            target.follow(press, action: isIgnored ? nil : action)
            return false
        })
    }
}

/// Stands in for the target that SwiftUI gave the list's table, and passes the
/// table's clicks on to it. The table itself decides what is a click and what is a
/// drag, so this doesn't depend on which events come after the click.
@MainActor
private final class TableClickTarget: NSObject {
    nonisolated(unsafe) private weak var originalTarget: AnyObject?
    private var originalAction: Selector?
    /// The selected row that the current press is on, and what a click on it does.
    private var pressed: (row: Int, action: @MainActor () -> Void)?

    /// Call this before the table gets the press.
    func follow(_ press: NSEvent, action: (@MainActor () -> Void)?) {
        pressed = nil
        guard let action, press.modifierFlags.isDisjoint(with: [.command, .shift, .option, .control]),
              let (table, row) = row(under: press), row == table.selectedRow
        else { return }
        // At every press, as SwiftUI may have replaced the table or set its target again.
        if table.target !== self {
            originalTarget = table.target
            originalAction = table.action
            table.target = self
            table.action = #selector(clicked)
        }
        pressed = (row, action)
    }

    @objc private func clicked(_ table: NSTableView) {
        if let originalAction { NSApp.sendAction(originalAction, to: originalTarget, from: table) }
        guard let pressed else { return }
        self.pressed = nil
        if table.clickedRow == pressed.row { pressed.action() }
    }

    // The table sends other actions to its target too, such as for a double click.
    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || originalTarget?.responds(to: selector) == true
    }

    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? { originalTarget }

    private func row(under press: NSEvent) -> (NSTableView, Int)? {
        guard let content = press.window?.contentView, let frame = content.superview,
              var view = content.hitTest(frame.convert(press.locationInWindow, from: nil))
        else { return nil }
        while !(view is NSTableView) {
            // The triangle that opens and closes a folder. The table calls that a click too.
            if view is NSButton { return nil }
            guard let superview = view.superview else { return nil }
            view = superview
        }
        guard let table = view as? NSTableView else { return nil }
        return (table, table.row(at: table.convert(press.locationInWindow, from: nil)))
    }
}
