import AppKit
@testable import Rolltop
import RolltopEditor
import Testing

/// How the number gets onto the app's icon, with a stand-in for the Dock.
@MainActor
@Suite struct DockIconTests {
    private final class Tile: DockTile {
        var contentView: NSView?
        private(set) var drawings = 0

        func display() { drawings += 1 }

        var label: String? { (contentView as? DockIconView)?.label }
    }

    private let tile = Tile()

    @Test func showsTheNumber() {
        let icon = DockIcon(tile: tile)
        icon.show("1")
        #expect(tile.label == "1")
        let view = tile.contentView
        icon.show("12")
        #expect(tile.label == "12")
        // The same view, which has loaded the icon.
        #expect(tile.contentView === view)
        #expect(tile.drawings == 2)
    }

    @Test func goesBackToTheNormalIcon() {
        let icon = DockIcon(tile: tile)
        // At launch, macOS already draws it.
        icon.show(nil)
        #expect(tile.drawings == 0)
        icon.show("1")
        icon.show(nil)
        #expect(tile.contentView == nil)
        #expect(tile.drawings == 2)
        icon.show("1")
        #expect(tile.label == "1")
        #expect(tile.drawings == 3)
    }

    @Test func drawsTheSameNumberOnce() {
        let icon = DockIcon(tile: tile)
        for _ in 0..<3 { icon.show("5") }
        #expect(tile.drawings == 1)
        for _ in 0..<3 { icon.show(nil) }
        #expect(tile.drawings == 2)
    }

    /// A circle for one digit, then wider, but never past the left edge. Nothing else of the icon
    /// changes.
    @Test(arguments: [1, 2]) func badgeGrowsWithTheNumber(scale: Int) throws {
        let widths = try ["1", "12", "123", "1234567", "12345678901234567890"].map { label in
            let picture = try draw(label, scale: scale)
            // Through the badge below its digits, where a circle 50 points wide measures 36.
            let row = (0..<picture.pixelsWide).filter { isGreen(picture, x: $0, y: 42 * scale) }
            let below = (0..<picture.pixelsWide).filter { isGreen(picture, x: $0, y: 60 * scale) }
            #expect(below.isEmpty)
            #expect(try #require(row.first) > 0)
            return row.count / scale
        }
        #expect(widths == widths.sorted())
        #expect((34...38).contains(widths[0]))
        #expect(widths[1] < widths[2] && widths[2] < widths[3])
        #expect(widths[4] <= 128)
    }

    /// On a plain white icon.
    private func draw(_ label: String, scale: Int) throws -> NSBitmapImageRep {
        let icon = NSImage(size: NSSize(width: 128, height: 128), flipped: false) {
            NSColor.white.setFill()
            $0.fill()
            return true
        }
        let view = DockIconView(icon: icon)
        view.label = label
        let picture = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 128 * scale, pixelsHigh: 128 * scale, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ))
        picture.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: picture)
        return picture
    }

    private func isGreen(_ picture: NSBitmapImageRep, x: Int, y: Int) -> Bool {
        guard let color = picture.colorAt(x: x, y: y) else { return false }
        return color.greenComponent > color.redComponent + 0.25
    }
}
