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
