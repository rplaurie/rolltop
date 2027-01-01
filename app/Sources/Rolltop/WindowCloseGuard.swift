import AppKit
import SwiftUI

/// Asks `mayClose` before the window it's in closes.
///
/// SwiftUI has no such hook, so this puts a delegate in front of SwiftUI's own
/// and passes everything else on to it.
struct WindowCloseGuard: NSViewRepresentable {
    let mayClose: () -> Bool

    func makeNSView(context: Context) -> GuardView { GuardView() }

    func updateNSView(_ view: GuardView, context: Context) {
        view.guardingDelegate.mayClose = mayClose
    }

    final class GuardView: NSView {
        let guardingDelegate = GuardingDelegate()

        /// The window goes on without this, such as with the lock screen.
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if let window, window.delegate === guardingDelegate { window.delegate = guardingDelegate.original }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window.delegate !== guardingDelegate else { return }
            guardingDelegate.original = window.delegate
            window.delegate = guardingDelegate
        }
    }

    final class GuardingDelegate: NSObject, NSWindowDelegate {
        weak var original: (any NSWindowDelegate)?
        var mayClose: () -> Bool = { true }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            mayClose() && (original?.windowShouldClose?(sender) ?? true)
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || original?.responds(to: selector) == true
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            original?.responds(to: selector) == true ? original : super.forwardingTarget(for: selector)
        }
    }
}
