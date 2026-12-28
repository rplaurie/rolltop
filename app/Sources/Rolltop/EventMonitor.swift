import AppKit
import SwiftUI

/// Sees the window's events before anything else in it does. For the few things
/// that SwiftUI's lists and search field don't report.
struct EventMonitor: NSViewRepresentable {
    let events: NSEvent.EventTypeMask
    /// Returns whether it used the event up, so that nothing else gets it.
    let handle: (NSEvent) -> Bool

    func makeNSView(context: Context) -> MonitorView { MonitorView(events: events) }

    func updateNSView(_ view: MonitorView, context: Context) { view.handle = handle }

    final class MonitorView: NSView {
        private let events: NSEvent.EventTypeMask
        private var monitor: Any?
        var handle: (NSEvent) -> Bool = { _ in false }

        init(events: NSEvent.EventTypeMask) {
            self.events = events
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Not used") }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
                guard let self, event.window === window else { return event }
                return handle(event) ? nil : event
            }
        }
    }
}

extension View {
    /// Calls `action` after a click on the row that is already selected in the
    /// window's sidebar. It only watches the click: a gesture on the rows would
    /// keep the sidebar from selecting and dragging them.
    func onClickOfSelectedRow(perform action: @escaping @MainActor () -> Void) -> some View {
        background(EventMonitor(events: .leftMouseDown) { press in
            if press.clickCount == 1, press.shortcutModifiers.isEmpty, isOnSelectedRow(press) {
                let start = press.locationInWindow
                // The sidebar follows the mouse in a run loop mode of its own, so
                // this runs once the button is up or the row is being dragged.
                RunLoop.main.perform(inModes: [.default]) {
                    MainActor.assumeIsolated {
                        guard let last = NSApp.currentEvent, last.type == .leftMouseUp else { return }
                        let end = last.locationInWindow
                        if abs(end.x - start.x) < 4, abs(end.y - start.y) < 4 { action() }
                    }
                }
            }
            return false
        })
    }

    /// Calls `action` for Return and the down arrow while the window's search field
    /// has the keyboard focus. `action` returns whether it used the key.
    func onLeavingSearchField(isFocused: Bool, perform action: @escaping () -> Bool) -> some View {
        background(EventMonitor(events: .keyDown) { press in
            guard isFocused, press.shortcutModifiers.isEmpty,
                  press.specialKey == .downArrow || press.specialKey == .carriageReturn || press.specialKey == .enter,
                  // An input method needs these keys while it's composing.
                  let field = press.window?.firstResponder as? NSTextView, !field.hasMarkedText()
            else { return false }
            return action()
        })
    }
}

@MainActor
private func isOnSelectedRow(_ event: NSEvent) -> Bool {
    guard let content = event.window?.contentView, let frame = content.superview,
          var view = content.hitTest(frame.convert(event.locationInWindow, from: nil))
    else { return false }
    while !(view is NSTableView) {
        // The triangle that opens and closes a folder.
        if view is NSButton { return false }
        guard let superview = view.superview else { return false }
        view = superview
    }
    guard let table = view as? NSTableView else { return false }
    let row = table.row(at: table.convert(event.locationInWindow, from: nil))
    return row >= 0 && row == table.selectedRow
}

private extension NSEvent {
    var shortcutModifiers: ModifierFlags { modifierFlags.intersection([.command, .shift, .option, .control]) }
}
