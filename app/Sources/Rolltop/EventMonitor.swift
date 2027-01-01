import AppKit
import SwiftUI

/// Sees the window's events before anything else in it does. For the few things
/// that SwiftUI's lists and search field don't report.
struct EventMonitor: NSViewRepresentable {
    let events: NSEvent.EventTypeMask
    /// In a sheet, sees the events of the window behind it instead. macOS keeps them from that window.
    var isBehindSheet = false
    /// Returns whether it used the event up, so that nothing else gets it.
    let handle: (NSEvent) -> Bool

    func makeNSView(context: Context) -> MonitorView { MonitorView(events: events, isBehindSheet: isBehindSheet) }

    func updateNSView(_ view: MonitorView, context: Context) { view.handle = handle }

    final class MonitorView: NSView {
        private let events: NSEvent.EventTypeMask
        private let isBehindSheet: Bool
        private var monitor: Any?
        var handle: (NSEvent) -> Bool = { _ in false }

        init(events: NSEvent.EventTypeMask, isBehindSheet: Bool) {
            (self.events, self.isBehindSheet) = (events, isBehindSheet)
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
                guard let self, let watched = isBehindSheet ? window?.sheetParent : window, event.window === watched else { return event }
                return handle(event) ? nil : event
            }
        }
    }
}

extension View {
    /// Calls `action` for a click on the window behind this sheet.
    func onClickOutsideSheet(perform action: @escaping () -> Void) -> some View {
        background(EventMonitor(events: .leftMouseDown, isBehindSheet: true) { _ in
            action()
            return true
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

private extension NSEvent {
    var shortcutModifiers: ModifierFlags { modifierFlags.intersection([.command, .shift, .option, .control]) }
}
