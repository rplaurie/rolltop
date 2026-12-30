import AppKit
import RolltopEditor
import RolltopNotes
import SwiftUI

/// Attaches the sidebar to the left side of the window, over its whole height.
/// NavigationSplitView can't do that: macOS 26 draws its sidebar as a floating card.
struct SidebarColumn<Content: View>: View {
    static var lineWidth: CGFloat { 1 }

    let isShown: Bool
    let width: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        // Hidden, it stays there without a width, so it keeps its scroll position and can
        // scroll to a new folder at once.
        content()
            .frame(width: width)
            .frame(width: isShown ? width : 0, alignment: .trailing)
            .clipped()
            .disabled(!isShown)
            .accessibilityHidden(!isShown)
            // This and the line also go behind the title bar.
            .background(Color(nsColor: Palette.sidebar))
        Color(nsColor: Palette.line)
            .frame(width: isShown ? Self.lineWidth : 0)
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }
}

/// The strip along the sidebar's edge that the user drags to resize it.
struct SidebarEdge: View {
    let sidebar: SidebarState
    /// How wide the sidebar is in this window now, and how wide it can be.
    let width: CGFloat
    let limit: CGFloat
    /// Whether the user can see the edge.
    let isActive: Bool

    /// Mostly on the sidebar's side of the line, because the open note is above the other.
    private static let thickness: CGFloat = 7

    var body: some View {
        EdgeHandle(width: width, isActive: isActive) { sidebar.dragEdge(to: $0, limit: limit) }
            .frame(width: Self.thickness)
            .accessibilityElement()
            .accessibilityLabel("Sidebar width")
            .accessibilityValue("\(Int(width)) points")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: sidebar.resize(to: min(width + 10, limit))
                case .decrement: sidebar.resize(to: width - 10)
                @unknown default: break
                }
            }
            .offset(x: width + SidebarColumn<EmptyView>.lineWidth - Self.thickness)
            .accessibilityHidden(!isActive)
    }
}

/// An AppKit view, because it lies above the edge of the list, which is one too.
private struct EdgeHandle: NSViewRepresentable {
    let width: CGFloat
    let isActive: Bool
    /// Takes how wide the sidebar would be with its edge at the pointer.
    let drag: (CGFloat) -> Void

    func makeNSView(context: Context) -> HandleView { HandleView() }

    func updateNSView(_ view: HandleView, context: Context) {
        view.width = width
        view.isActive = isActive
        view.drag = drag
    }

    final class HandleView: NSView {
        var width: CGFloat = 0
        /// Inactive, it stays where it is, so that a drag that hides the sidebar can still
        /// bring it back.
        var isActive = true {
            didSet { if isActive != oldValue { window?.invalidateCursorRects(for: self) } }
        }
        var drag: (CGFloat) -> Void = { _ in }
        /// From the pointer to the sidebar's edge when the drag began.
        private var offset: CGFloat = 0

        override var mouseDownCanMoveWindow: Bool { false }

        // Dragging an edge also works in a window that isn't in front.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? { isActive ? super.hitTest(point) : nil }

        override func resetCursorRects() {
            if isActive { addCursorRect(bounds, cursor: .columnResize) }
        }

        override func mouseDown(with event: NSEvent) { offset = width - event.locationInWindow.x }

        override func mouseDragged(with event: NSEvent) { drag(event.locationInWindow.x + offset) }
    }
}

/// The toolbar's button that hides and shows the sidebar. While the sidebar shows, it
/// takes up the toolbar's part above it, so that the other buttons are above the main pane.
struct SidebarToggle: View {
    let isShown: Bool
    let sidebarWidth: CGFloat
    /// How long the sidebar takes to slide, or 0.
    let duration: TimeInterval
    let toggle: () -> Void
    /// Where this begins in the window: after the window's buttons, which aren't there in
    /// full screen.
    @State private var start: CGFloat = 96

    var body: some View {
        Button(action: toggle) {
            Label(isShown ? "Hide Sidebar" : "Show Sidebar", systemImage: "sidebar.left")
        }
        .help(isShown ? "Hide the sidebar (⌃⌘S)" : "Show the sidebar (⌃⌘S)")
        .frame(minWidth: isShown ? max(sidebarWidth - start, 0) : nil, alignment: .trailing)
        .background(ToolbarPlace(isSidebarShown: isShown, duration: duration) { start = $0 })
    }
}

/// Reports how far a button in the toolbar is from the window's left edge. When the sidebar shows
/// or hides, it fades the toolbar to its new state.
private struct ToolbarPlace: NSViewRepresentable {
    let isSidebarShown: Bool
    let duration: TimeInterval
    let report: (CGFloat) -> Void

    func makeNSView(context: Context) -> PlaceView { PlaceView(isSidebarShown: isSidebarShown) }

    func updateNSView(_ view: PlaceView, context: Context) {
        view.report = report
        guard view.isSidebarShown != isSidebarShown else { return }
        view.isSidebarShown = isSidebarShown
        view.fadeToolbar(duration: duration)
    }

    final class PlaceView: NSView {
        var isSidebarShown: Bool
        var report: (CGFloat) -> Void = { _ in }
        private var reported: CGFloat?
        private var observers: [any NSObjectProtocol] = []

        init(isSidebarShown: Bool) {
            self.isSidebarShown = isSidebarShown
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Not used") }

        /// The toolbar gives its items their new places at once, soon after this. They fade over
        /// to there, because the glass behind them wouldn't slide along.
        func fadeToolbar(duration: TimeInterval) {
            let toolbar = sequence(first: self, next: \.superview).first { $0.className == "NSToolbarView" }
            toolbar?.fadeToChanges(duration: duration)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard window != nil else { return }
            // The toolbar moves without a new layout here. In full screen it's in a
            // window of its own, so these come from another window.
            observers = [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification].map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.measure() }
                }
            }
            measure()
        }

        override func layout() {
            super.layout()
            measure()
        }

        /// Later, because the toolbar places its items after this.
        private func measure() {
            DispatchQueue.main.async { [weak self] in
                guard let self, window != nil else { return }
                let x = convert(bounds, to: nil).minX.rounded()
                guard x != reported else { return }
                reported = x
                report(x)
            }
        }
    }
}
