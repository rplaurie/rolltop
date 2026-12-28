import AppKit
import RolltopEditor
import RolltopNotes
import SwiftUI

extension View {
    /// Fades the chrome in and out for focus mode: a sheet of paper fades in over
    /// the window, and the title bar with the toolbar becomes transparent. The
    /// open note has to be above this view. `pane` is where the main pane is, in
    /// the window's coordinates as SwiftUI has them.
    func focusModeChrome(_ focusMode: FocusMode, pane: CGRect, duration: TimeInterval) -> some View {
        modifier(FocusModeChrome(focusMode: focusMode, pane: pane, duration: duration))
    }
}

private struct FocusModeChrome: ViewModifier {
    let focusMode: FocusMode
    let pane: CGRect
    /// How long the fade takes, or 0 for none.
    let duration: TimeInterval

    func body(content: Content) -> some View {
        content
            .overlay {
                Color(nsColor: Palette.paper)
                    // Takes the clicks meant for what it hides.
                    .contentShape(Rectangle())
                    .onTapGesture {}
                    .opacity(focusMode.hidesChrome ? 1 : 0)
                    .animation(duration > 0 ? .easeInOut(duration: duration) : nil, value: focusMode.hidesChrome)
                    .allowsHitTesting(focusMode.hidesChrome)
                    .accessibilityHidden(true)
                    .ignoresSafeArea()
            }
            .background(
                WindowChrome(focusMode: focusMode, hidesTitleBar: focusMode.hidesChrome, duration: duration, pane: pane)
            )
    }
}

/// Fades the window's title bar, colours the window, and tells focus mode where
/// the pointer is.
private struct WindowChrome: NSViewRepresentable {
    let focusMode: FocusMode
    let hidesTitleBar: Bool
    let duration: TimeInterval
    let pane: CGRect

    func makeNSView(context: Context) -> ChromeView { ChromeView(focusMode: focusMode) }

    func updateNSView(_ view: ChromeView, context: Context) {
        view.pane = pane
        view.setTitleBarHidden(hidesTitleBar, duration: duration)
    }

    final class ChromeView: NSView {
        private let focusMode: FocusMode
        private var isTitleBarHidden = false
        private var pointerArea: NSTrackingArea?
        var pane = CGRect.zero

        init(focusMode: FocusMode) {
            self.focusMode = focusMode
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Not used") }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if let pointerArea { window?.contentView?.removeTrackingArea(pointerArea) }
            pointerArea = nil
            // Whatever the window shows next, such as the lock screen, needs its title bar.
            if newWindow == nil { titleBar?.alphaValue = 1 }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, let content = window.contentView else { return }
            window.backgroundColor = Palette.paper
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self
            )
            content.addTrackingArea(area)
            pointerArea = area
            titleBar?.alphaValue = isTitleBarHidden ? 0 : 1
        }

        /// The view that holds the window's buttons, title and toolbar. In full
        /// screen macOS moves it to a window of its own.
        private var titleBar: NSView? {
            window?.standardWindowButton(.closeButton)?.superview?.superview
        }

        func setTitleBarHidden(_ hidden: Bool, duration: TimeInterval) {
            guard hidden != isTitleBarHidden else { return }
            isTitleBarHidden = hidden
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                titleBar?.animator().alphaValue = hidden ? 0 : 1
            }
        }

        override func mouseMoved(with event: NSEvent) { followPointer() }
        override func mouseEntered(with event: NSEvent) { followPointer() }
        // Also sent when the pointer moves onto the title bar in full screen, which
        // is a window of its own there, so where the pointer is still matters.
        override func mouseExited(with event: NSEvent) { followPointer() }

        private func followPointer() {
            guard let window else { return }
            pointerMoved(to: window.convertPoint(fromScreen: NSEvent.mouseLocation))
        }

        /// `point` is in the window's coordinates, with y going up.
        func pointerMoved(to point: NSPoint) {
            guard let content = window?.contentView else { return }
            let bounds = content.convert(content.bounds, to: nil)
            let paneFromBottom = CGRect(x: pane.minX, y: bounds.maxY - pane.maxY, width: pane.width, height: pane.height)
            focusMode.pointerMoved(to: point, window: bounds, text: paneFromBottom)
        }
    }
}
