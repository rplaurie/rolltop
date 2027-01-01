import CoreGraphics
import Foundation
import Observation

/// Whether a window's sidebar shows, and how wide it is. The width is saved.
@MainActor
@Observable
public final class SidebarState {
    public static let widths: ClosedRange<CGFloat> = 170...340
    public static let standardWidth: CGFloat = 210
    private static let key = "sidebarWidth"

    public var isShown: Bool {
        didSet { if isShown, !hasBeenShown { hasBeenShown = true } }
    }
    /// False until the sidebar shows for the first time. Until then it needn't be made, which takes
    /// as long as the rest of a new window.
    public private(set) var hasBeenShown: Bool
    /// In points. Always in `widths`.
    public private(set) var width: CGFloat

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults, isShown: Bool = true) {
        self.defaults = defaults
        self.isShown = isShown
        hasBeenShown = isShown
        width = (defaults.object(forKey: Self.key) as? Double).map { Self.valid($0) } ?? Self.standardWidth
    }

    /// Makes the sidebar `width` wide, or as near to it as it can be.
    public func resize(to width: CGFloat) {
        let new = Self.valid(width)
        guard new != self.width else { return }
        self.width = new
        defaults.set(Double(new), forKey: Self.key)
    }

    /// Follows the pointer while the user drags the sidebar's edge to `x`. Far to the
    /// left of the least width, the sidebar hides. It returns if the pointer does.
    /// `limit` is how wide it can be in this window.
    public func dragEdge(to x: CGFloat, limit: CGFloat) {
        let shows = x >= Self.widths.lowerBound / 2
        if isShown != shows { isShown = shows }
        if shows { resize(to: min(x, limit)) }
    }

    private static func valid(_ width: CGFloat) -> CGFloat {
        guard width.isFinite else { return standardWidth }
        return min(max(width.rounded(), widths.lowerBound), widths.upperBound)
    }
}
