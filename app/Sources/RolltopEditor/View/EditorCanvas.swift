import AppKit

/// Where the text column goes in a window whose other panes take up some of its
/// width. All positions are in the window, from its left edge.
///
/// The column is always as wide as fits in the pane, also when it's centred in
/// the window. So centring it moves the text without wrapping any line anew.
public struct EditorPlacement: Equatable, Sendable {
    /// The pane that the editor belongs to. While the sidebar slides, where the pane will be then.
    public var paneX: CGFloat
    public var paneWidth: CGFloat
    /// Where the pane's left edge is now, at the edge of the sliding sidebar. The text is laid
    /// out for `paneWidth` at once, and only moves along with this.
    public var movingX: CGFloat
    public var windowWidth: CGFloat
    /// Whether the column is centred in the window instead of in the pane.
    public var isCentered: Bool
    /// Whether the editor covers the whole window or only the pane.
    public var coversWindow: Bool
    /// Whether the sidebar shows. When this changes, the reader's place in the text stays.
    public var hasSidebar: Bool
    /// How long the column takes to move when `isCentered` changes.
    public var duration: TimeInterval

    public init(
        paneX: CGFloat, paneWidth: CGFloat, windowWidth: CGFloat,
        isCentered: Bool, coversWindow: Bool, hasSidebar: Bool = true, duration: TimeInterval
    ) {
        self.paneX = paneX
        movingX = paneX
        self.paneWidth = paneWidth
        self.windowWidth = windowWidth
        self.isCentered = isCentered
        self.coversWindow = coversWindow
        self.hasSidebar = hasSidebar
        self.duration = duration
    }

    /// The frame to give the editor.
    public var x: CGFloat { coversWindow ? 0 : movingX }
    public var width: CGFloat { coversWindow ? windowWidth : movingWidth }

    private var movingWidth: CGFloat { paneX + paneWidth - movingX }

    /// The part of the window that the column is centred in.
    var stage: (x: CGFloat, width: CGFloat) { isCentered ? (0, windowWidth) : (paneX, paneWidth) }

    /// The same as if the pane were where its edge is now.
    fileprivate var moving: EditorPlacement {
        var moving = self
        (moving.paneX, moving.paneWidth) = (movingX, movingWidth)
        return moving
    }
}

/// Can have its scroll bar somewhere else than at its right edge.
final class EditorScrollView: NSScrollView {
    /// How far to the right the scroll bar is from there.
    var scrollerDistance: CGFloat = 0 {
        didSet { tile() }
    }

    override func tile() {
        super.tile()
        guard scrollerDistance != 0, let verticalScroller else { return }
        verticalScroller.setFrameOrigin(NSPoint(x: verticalScroller.frame.minX + scrollerDistance, y: verticalScroller.frame.minY))
    }
}

/// Holds the editor's scroll view and puts it where an `EditorPlacement` says.
public final class EditorCanvas: NSView {
    let scrollView: EditorScrollView
    let textView: MarkdownTextView
    private var placement: EditorPlacement?

    init(scrollView: EditorScrollView, textView: MarkdownTextView) {
        self.scrollView = scrollView
        self.textView = textView
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        // For the slide.
        scrollView.wantsLayer = true
        addSubview(scrollView)
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(didScroll), name: NSView.boundsDidChangeNotification, object: scrollView.contentView
        )
    }

    /// Also when the size changes.
    @objc private func didScroll() { textView.spellingChecks.viewDidScroll() }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used") }

    public override var isFlipped: Bool { true }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        placeScrollView()
    }

    func place(_ new: EditorPlacement?) {
        guard new != placement else { return }
        let old = placement
        placement = new
        // The window has the paper then, with the shadow of the pane next to it.
        textView.drawsBackground = new == nil
        if let old, let new, old.hasSidebar != new.hasSidebar, textView.columnWidth(in: new) != textView.columnWidth(in: old) {
            wrapAnew(new)
        } else {
            textView.wrappingWidth = new?.paneWidth
            placeScrollView()
        }
        if let old, let new, old.isCentered != new.isCentered {
            scrollView.slide(from: columnX(old) - columnX(new), duration: new.duration)
        }
    }

    /// Gives the lines their new width, without scrolling the reader's place away.
    private func wrapAnew(_ new: EditorPlacement) {
        textView.keepingPlace {
            // In this order, or AppKit lays out all the text for the old lines in the new view.
            textView.wrappingWidth = new.paneWidth
            placeScrollView()
            // This makes TextKit estimate the height of all the text. Without that, AppKit takes
            // what `keepingPlace` lays out for all there is, and scrolls to the start.
            textView.textLayoutManager?.textViewportLayoutController.layoutViewport()
        }
        if new.movingX != new.paneX { fadeToChanges(duration: Self.wrappingDuration) }
    }

    /// How long the old lines take to fade out. As long as the sidebar slides.
    private static let wrappingDuration: TimeInterval = 0.2

    /// While the sidebar slides, this only moves the scroll view, and the text isn't laid out again.
    private func placeScrollView() {
        var frame = bounds
        if let placement {
            frame.origin.x = columnX(placement.moving) - textView.columnInset(in: placement) - placement.x
            frame.size.width = placement.stage.width
        }
        if scrollView.frame != frame { scrollView.frame = frame }
        // A scroll bar that always shows would be all that's left around the text.
        scrollView.scrollerStyle = placement?.isCentered == true ? .overlay : NSScroller.preferredScrollerStyle
        if let placement {
            // To the right edge of the pane.
            let distance = placement.stage.x + placement.stage.width - placement.x - frame.maxX
            if scrollView.scrollerDistance != distance { scrollView.scrollerDistance = distance }
        }
    }

    private func columnX(_ placement: EditorPlacement) -> CGFloat {
        placement.stage.x + textView.columnInset(in: placement)
    }
}

private extension MarkdownTextView {
    func columnWidth(in placement: EditorPlacement) -> CGFloat {
        columnWidth(in: placement.stage.width, wrappingIn: placement.paneWidth)
    }

    func columnInset(in placement: EditorPlacement) -> CGFloat {
        columnInset(in: placement.stage.width, wrappingIn: placement.paneWidth)
    }
}
