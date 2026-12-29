import AppKit

/// Where the text column goes in a window whose other panes take up some of its
/// width. All positions are in the window, from its left edge.
///
/// The column is always as wide as fits in the pane, also when it's centred in
/// the window. So centring it moves the text without wrapping any line anew.
public struct EditorPlacement: Equatable {
    /// The pane that the editor belongs to.
    public var paneX: CGFloat
    public var paneWidth: CGFloat
    public var windowWidth: CGFloat
    /// Whether the column is centred in the window instead of in the pane.
    public var isCentered: Bool
    /// Whether the editor covers the whole window or only the pane.
    public var coversWindow: Bool
    /// How long the column takes to move when `isCentered` changes.
    public var duration: TimeInterval

    public init(
        paneX: CGFloat, paneWidth: CGFloat, windowWidth: CGFloat,
        isCentered: Bool, coversWindow: Bool, duration: TimeInterval
    ) {
        self.paneX = paneX
        self.paneWidth = paneWidth
        self.windowWidth = windowWidth
        self.isCentered = isCentered
        self.coversWindow = coversWindow
        self.duration = duration
    }

    /// The frame to give the editor.
    public var x: CGFloat { coversWindow ? 0 : paneX }
    public var width: CGFloat { coversWindow ? windowWidth : paneWidth }

    /// The part of the window that the column is centred in.
    var stage: (x: CGFloat, width: CGFloat) { isCentered ? (0, windowWidth) : (paneX, paneWidth) }
}

/// Holds the editor's scroll view and puts it where an `EditorPlacement` says.
public final class EditorCanvas: NSView {
    let scrollView: NSScrollView
    let textView: MarkdownTextView
    private var placement: EditorPlacement?

    init(scrollView: NSScrollView, textView: MarkdownTextView) {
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
        textView.wrappingWidth = new?.paneWidth
        // The window has the paper then, with the shadow of the pane next to it.
        textView.drawsBackground = new == nil
        placeScrollView()
        if let old, let new, old.isCentered != new.isCentered, new.duration > 0 {
            slide(from: columnX(old) - columnX(new), duration: new.duration)
        }
    }

    private func placeScrollView() {
        var frame = bounds
        if let placement {
            frame.origin.x = placement.stage.x - placement.x
            frame.size.width = placement.stage.width
        }
        if scrollView.frame != frame { scrollView.frame = frame }
        // A scroll bar that always shows would be all that's left around the text.
        scrollView.scrollerStyle = placement?.isCentered == true ? .overlay : NSScroller.preferredScrollerStyle
    }

    private func columnX(_ placement: EditorPlacement) -> CGFloat {
        placement.stage.x + textView.columnInset(in: placement.stage.width)
    }

    /// Shows the text `distance` to the right of its place and moves it there.
    /// Slides add up, so one that starts during another continues smoothly.
    private func slide(from distance: CGFloat, duration: TimeInterval) {
        let animation = CABasicAnimation(keyPath: "position.x")
        animation.fromValue = distance
        animation.toValue = 0
        animation.isAdditive = true
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        // A key of its own, or it would replace a slide that's under way.
        scrollView.layer?.add(animation, forKey: "slide \(UUID())")
    }
}
