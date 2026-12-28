import Foundation
import Observation

/// Focus mode: hides everything around the text until the user needs it.
///
/// "Chrome" is the sidebar, the toolbar and the title bar. While
/// focus mode is on it's hidden, except while the pointer or the keyboard focus
/// is in it.
@MainActor
@Observable
public final class FocusMode {
    /// How long the chrome stays after the pointer leaves it.
    public static let lingering: Duration = .milliseconds(400)
    /// How close to a window edge the pointer has to be, in points.
    static let edge: CGFloat = 16

    public private(set) var isOn = false
    /// Whether the keyboard focus is in the sidebar. The view
    /// keeps it up to date.
    public var hasKeyboardInChrome = false
    private var hasPointerInChrome = false
    /// Whether the pointer is over the chrome, also while focus mode is off.
    @ObservationIgnored private var isPointerOverChrome = false
    /// True from turning focus mode on with the pointer over the chrome, such as
    /// on the toolbar's button, until the pointer has left it.
    @ObservationIgnored private var ignoresPointer = false

    @ObservationIgnored private let scheduler: any Scheduler
    @ObservationIgnored private var hiding: (any ScheduledAction)?

    public init(scheduler: any Scheduler = TaskScheduler()) {
        self.scheduler = scheduler
    }

    public var hidesChrome: Bool { isOn && !hasPointerInChrome && !hasKeyboardInChrome }

    /// Turns focus mode on. The chrome goes even if the pointer is over it, and
    /// comes back when the pointer next reaches an edge.
    public func enter() {
        cancelHiding()
        hasPointerInChrome = false
        ignoresPointer = isPointerOverChrome
        isOn = true
    }

    /// Turns focus mode off. Returns false if it was off already.
    @discardableResult
    public func leave() -> Bool {
        guard isOn else { return false }
        cancelHiding()
        isOn = false
        return true
    }

    public func toggle() {
        if !leave() { enter() }
    }

    /// Follows the pointer. Rectangles and the point share one coordinate space
    /// with y going up. `text` is the main pane, which has no chrome in it.
    public func pointerMoved(to point: CGPoint, window: CGRect, text: CGRect) {
        isPointerOverChrome = isInChrome(point, window: window, text: text)
        guard isOn else { return }
        if !isPointerOverChrome { ignoresPointer = false }
        if isPointerOverChrome {
            if ignoresPointer { return }
            cancelHiding()
            if !hasPointerInChrome { hasPointerInChrome = true }
        } else if hasPointerInChrome, hiding == nil {
            hiding = scheduler.schedule(after: Self.lingering) { [weak self] in
                self?.hiding = nil
                self?.hasPointerInChrome = false
            }
        }
    }

    private func isInChrome(_ point: CGPoint, window: CGRect, text: CGRect) -> Bool {
        guard window.contains(point) else { return false }
        if !window.insetBy(dx: Self.edge, dy: Self.edge).contains(point) { return true }
        // The whole title bar counts as an edge, because its buttons still work
        // while they're invisible.
        if point.y >= text.maxY { return true }
        // Elsewhere, the chrome keeps the pointer only once it's showing.
        return !hidesChrome && !text.contains(point)
    }

    private func cancelHiding() {
        hiding?.cancel()
        hiding = nil
    }
}
