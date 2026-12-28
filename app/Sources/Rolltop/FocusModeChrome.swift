import AppKit
import RolltopEditor
import RolltopNotes
import SwiftUI

extension View {
    /// Fades the chrome around the text in and out for focus mode. `text` is
    /// where the text is, in the window's coordinates as SwiftUI has them.
    ///
    /// Nothing is resized or taken away, so the text stays exactly where it is:
    /// a sheet of paper fades in over the sidebar and the note list, and the
    /// title bar with the toolbar becomes transparent.
    func focusModeChrome(_ focusMode: FocusMode, text: CGRect) -> some View {
        modifier(FocusModeChrome(focusMode: focusMode, text: text))
    }
}

private struct FocusModeChrome: ViewModifier {
    static let duration = 0.3

    let focusMode: FocusMode
    let text: CGRect
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let duration = reduceMotion ? 0 : Self.duration
        content
            .overlay {
                PaperAroundText(text: text)
                    .fill(Color(nsColor: Palette.paper), style: FillStyle(eoFill: true))
                    // Takes the clicks meant for what it hides, but not the text's.
                    .contentShape(PaperAroundText(text: text), eoFill: true)
                    .onTapGesture {}
                    .opacity(focusMode.hidesChrome ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeInOut(duration: duration), value: focusMode.hidesChrome)
                    .allowsHitTesting(focusMode.hidesChrome)
                    .accessibilityHidden(true)
                    .ignoresSafeArea()
            }
            .background(
                WindowChrome(focusMode: focusMode, hidesTitleBar: focusMode.hidesChrome, duration: duration, text: text)
            )
    }
}

/// The whole window except for the text.
private struct PaperAroundText: Shape {
    let text: CGRect

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        path.addRect(text.intersection(rect))
        return path
    }
}

/// Fades the window's title bar, colours the window, and tells focus mode where
/// the pointer is.
private struct WindowChrome: NSViewRepresentable {
    let focusMode: FocusMode
    let hidesTitleBar: Bool
    let duration: TimeInterval
    let text: CGRect

    func makeNSView(context: Context) -> ChromeView { ChromeView(focusMode: focusMode) }

    func updateNSView(_ view: ChromeView, context: Context) {
        view.text = text
        view.setTitleBarHidden(hidesTitleBar, duration: duration)
    }

    final class ChromeView: NSView {
        private let focusMode: FocusMode
        private var isTitleBarHidden = false
        private var pointerArea: NSTrackingArea?
        var text = CGRect.zero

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
            let textFromBottom = CGRect(x: text.minX, y: bounds.maxY - text.maxY, width: text.width, height: text.height)
            focusMode.pointerMoved(to: point, window: bounds, text: textFromBottom)
        }
    }
}
