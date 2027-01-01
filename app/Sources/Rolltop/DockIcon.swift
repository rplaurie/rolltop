import AppKit
import RolltopEditor

/// The part of `NSDockTile` that `DockIcon` uses, so that tests don't touch the Dock.
@MainActor
protocol DockTile: AnyObject {
    var contentView: NSView? { get set }
    func display()
}

extension NSDockTile: DockTile {}

/// Shows a number on the app's icon in the Dock, in green. macOS draws its own badge in red,
/// without a setting for the colour, so this draws the whole icon with a badge on it. Without a
/// number, macOS draws the icon.
///
/// To macOS this is a picture, not a badge. VoiceOver can't read the number in the Dock, but
/// does in the sidebar.
@MainActor
final class DockIcon {
    private let tile: any DockTile
    private var label: String?
    private lazy var view = DockIconView(icon: Self.icon)

    init(tile: any DockTile) {
        self.tile = tile
    }

    /// Draws only if the label is another one than before.
    func show(_ label: String?) {
        guard label != self.label else { return }
        self.label = label
        if let label {
            view.label = label
            if tile.contentView !== view { tile.contentView = view }
        } else {
            tile.contentView = nil
        }
        tile.display()
    }

    /// The icon as the Dock has it: macOS adds a shadow and a rim, and uses the style that the
    /// user has chosen for icons. `NSApp.applicationIconImage` is a copy at a single size, and
    /// the file in the bundle has neither.
    private static var icon: NSImage {
        NSRunningApplication.current.icon ?? NSApp.applicationIconImage
    }
}

/// The app's icon with a green badge, in the proportions of the system's.
final class DockIconView: NSView {
    /// The Dock lays out its badge on an icon of this size. These are the numbers of macOS 26.
    private static let side: CGFloat = 128
    private static let height: CGFloat = 50
    /// From the right edge of the icon. The system's badge is half a point higher, which is
    /// outside of what an app can draw.
    private static let trailing: CGFloat = 0.72
    /// Beside the text, on both sides together.
    private static let padding: CGFloat = 16
    private static let baseline: CGFloat = 16
    private static let font = NSFont.systemFont(ofSize: 25)

    var label = "" { didSet { needsDisplay = true } }
    private let icon: NSImage

    init(icon: NSImage) {
        self.icon = icon
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        icon.draw(in: bounds)
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.scaleBy(x: bounds.width / Self.side, y: bounds.height / Self.side)

        let (text, textWidth) = Self.line(label)
        let width = max(textWidth + Self.padding, Self.height)
        let badge = NSRect(
            x: Self.side - Self.trailing - width, y: Self.side - Self.height, width: width, height: Self.height
        )
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -1), blur: 4, color: CGColor(gray: 0, alpha: 0.25))
        Palette.badge.setFill()
        NSBezierPath(roundedRect: badge, xRadius: Self.height / 2, yRadius: Self.height / 2).fill()
        context.restoreGState()

        context.textPosition = CGPoint(x: badge.midX - textWidth / 2, y: badge.minY + Self.baseline)
        CTLineDraw(text, context)
    }

    /// Like the system, this shows the whole number for as long as it fits on the icon, which is
    /// up to seven digits, and then leaves out its middle.
    private static func line(_ label: String) -> (line: CTLine, width: CGFloat) {
        func line(_ text: String) -> CTLine {
            CTLineCreateWithAttributedString(NSAttributedString(
                string: text, attributes: [.font: font, .foregroundColor: NSColor.white]
            ))
        }
        let whole = line(label)
        let room = side - 2 * trailing - padding
        let fitting = CTLineCreateTruncatedLine(whole, room, .middle, line("…")) ?? whole
        return (fitting, CTLineGetTypographicBounds(fitting, nil, nil, nil))
    }
}
