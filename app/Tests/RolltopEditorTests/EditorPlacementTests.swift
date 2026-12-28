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
}
