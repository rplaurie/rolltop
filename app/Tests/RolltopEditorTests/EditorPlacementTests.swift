import AppKit
@testable import RolltopEditor
import SwiftUI
import Testing

/// Focus mode moves the text to the middle of the window without wrapping it anew.
@MainActor
@Suite struct EditorPlacementTests {
    private let controller = MarkdownEditorController()
    private let window: NSWindow
    private let text = "# Title\n\n" + String(repeating: "The path down to the water was steeper than we remembered. ", count: 60)

    init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 500), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
    }

    private func placement(sidebar: CGFloat, window: CGFloat, centered: Bool, covers: Bool? = nil, duration: TimeInterval = 0) -> EditorPlacement {
        EditorPlacement(
            paneX: sidebar, paneWidth: window - sidebar, windowWidth: window,
            isCentered: centered, coversWindow: covers ?? centered, duration: duration
        )
    }

    /// Shows the editor where `placement` says, as the app's window does.
    private func show(_ placement: EditorPlacement) throws -> MarkdownTextView {
        let editor = MarkdownEditor(text: .constant(text), controller: controller, hasTitle: true, placement: placement)
            .frame(width: placement.width, height: 500)
            .offset(x: placement.x)
            .frame(width: placement.windowWidth, height: 500, alignment: .topLeading)
        if let host = window.contentView as? NSHostingView<AnyView> {
            host.rootView = AnyView(editor)
        } else {
            window.contentView = NSHostingView(rootView: AnyView(editor))
        }
        window.setContentSize(NSSize(width: placement.windowWidth, height: 500))
        window.contentView?.layoutSubtreeIfNeeded()
        return try #require(controller.textView)
    }

    /// The left and right edge of the text column in the window.
    private func column(of view: MarkdownTextView) throws -> (left: CGFloat, right: CGFloat) {
        let left = view.convert(NSPoint(x: view.textContainerInset.width, y: 0), to: nil).x
        return (left, left + (try #require(view.textContainer)).size.width)
    }

    private func lineLengths(of view: MarkdownTextView) throws -> [Int] {
        var lengths: [Int] = []
        try #require(view.textLayoutManager).enumerateTextLayoutFragments(from: nil, options: .ensuresLayout) { fragment in
            lengths += fragment.textLineFragments.map(\.characterRange.length)
            return true
        }
        return lengths
    }

    // A pane that is wider than the column, and one that makes it narrower.
    @Test(arguments: [1200, 560] as [CGFloat])
    func centresTheTextWithoutWrappingItAnew(width: CGFloat) throws {
        let view = try show(placement(sidebar: 200, window: width, centered: false))
        let inPane = try column(of: view)
        let lines = try lineLengths(of: view)
        #expect(lines.count > 10)
        #expect(abs((inPane.left + inPane.right) / 2 - (200 + width) / 2) <= 1)
        view.scroll(NSPoint(x: 0, y: 150))

        #expect(try show(placement(sidebar: 200, window: width, centered: true)) === view)
        let inWindow = try column(of: view)
        #expect(abs((inWindow.left + inWindow.right) / 2 - width / 2) <= 1)
        #expect(try lineLengths(of: view) == lines)
        #expect(view.visibleRect.minY == 150)

        // The sidebar comes back over the text, which stays where it is.
        _ = try show(placement(sidebar: 200, window: width, centered: true, covers: false))
        #expect(try column(of: view) == inWindow)

        _ = try show(placement(sidebar: 200, window: width, centered: false))
        #expect(try column(of: view) == inPane)
        #expect(try lineLengths(of: view) == lines)
        #expect(view.visibleRect.minY == 150)
    }

    @Test func slidesUnlessMotionIsReduced() throws {
        func slides(_ view: MarkdownTextView) -> Int { view.enclosingScrollView?.layer?.animationKeys()?.count ?? 0 }
        let view = try show(placement(sidebar: 200, window: 1000, centered: false))
        #expect(slides(view) == 0)
        // Reduce Motion gives a duration of 0.
        _ = try show(placement(sidebar: 200, window: 1000, centered: true))
        #expect(slides(view) == 0)
        _ = try show(placement(sidebar: 200, window: 1000, centered: false, duration: 0.3))
        #expect(slides(view) == 1)
    }

    @Test func resizingThePaneDoesNotSlide() throws {
        let view = try show(placement(sidebar: 200, window: 1000, centered: false, duration: 0.3))
        _ = try show(placement(sidebar: 300, window: 1000, centered: false, duration: 0.3))
        #expect(view.enclosingScrollView?.layer?.animationKeys() == nil)
        let edges = try column(of: view)
        #expect(abs((edges.left + edges.right) / 2 - 650) <= 1)
    }

    /// While the sidebar slides, only `movingX` changes. The text and its scroll bar follow it.
    @Test(arguments: [1200, 700] as [CGFloat])
    func followsTheSidebarWithoutLayingOutAgain(width: CGFloat) throws {
        let view = try show(placement(sidebar: 200, window: width, centered: false))
        let shown = try column(of: view)
        view.scroll(NSPoint(x: 0, y: 150))

        var hidden = placement(sidebar: 0, window: width, centered: false)
        hidden.hasSidebar = false
        hidden.movingX = 200
        _ = try show(hidden)
        // The lines are as they will be, but begin where they were.
        #expect(try column(of: view).left == shown.left)
        let container = try #require(view.textContainer), columnWidth = container.size.width, inset = view.textContainerInset
        let scrollView = try #require(view.enclosingScrollView)
        #expect(columnWidth <= width - 48)
        var last = shown.left
        for x in stride(from: 150, through: 0, by: -50) as StrideThrough<CGFloat> {
            hidden.movingX = x
            _ = try show(hidden)
            let left = try column(of: view).left
            #expect(left < last)
            #expect(left >= x + 24)
            last = left
            #expect(container.size.width == columnWidth)
            #expect(view.textContainerInset == inset)
            if let scroller = scrollView.verticalScroller, !scroller.isHidden {
                #expect(abs(scroller.convert(scroller.bounds, to: nil).maxX - width) <= 1)
            }
        }
        #expect(try show(placement(sidebar: 0, window: width, centered: false)) === view)
        #expect(try column(of: view).left == last)
    }

    /// When the lines get longer or shorter, the line with the cursor stays at its height.
    @Test func theCursorsLineStaysWhenTheTextWrapsAnew() throws {
        let view = try show(placement(sidebar: 200, window: 700, centered: false))
        view.setSelectedRange(NSRange(location: 2000, length: 5))
        view.scrollRangeToVisible(view.selectedRange())
        window.contentView?.layoutSubtreeIfNeeded()
        func height() throws -> CGFloat { try #require(view.lineFrame(at: 2000)).minY - view.visibleRect.minY }
        let before = try height(), lines = try lineLengths(of: view)
        for hasSidebar in [false, true] {
            var new = placement(sidebar: hasSidebar ? 200 : 0, window: 700, centered: false)
            new.hasSidebar = hasSidebar
            _ = try show(new)
            #expect(abs(try height() - before) <= 1)
            #expect(try lineLengths(of: view) == lines || !hasSidebar)
            #expect(view.selectedRange() == NSRange(location: 2000, length: 5))
        }
    }
}
