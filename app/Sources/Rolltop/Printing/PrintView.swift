import AppKit
import RolltopEditor
import Synchronization

/// The pages of a print job, for the preview and for the printer. Works on any thread: macOS
/// asks for the preview on the main thread, and then prints on another one.
final class PrintJob: Sendable {
    private struct State {
        var options: PrintOptions
        var paper: PrintPaper?
        var scale: CGFloat = 1
        var pages: PrintedPages?
    }

    private let layout: PrintLayout
    private let state: Mutex<State>

    init(layout: PrintLayout, options: PrintOptions) {
        self.layout = layout
        state = Mutex(State(options: options))
    }

    var options: PrintOptions {
        get { state.withLock { $0.options } }
        set {
            state.withLock {
                guard $0.options != newValue else { return }
                $0.options = newValue
                $0.pages = nil
            }
        }
    }

    /// Makes the pages for the paper that the print panel is set to.
    func use(_ info: NSPrintInfo) {
        let paper = PrintPaper(info), scale = info.textScale
        state.withLock {
            $0.scale = scale
            guard $0.paper != paper else { return }
            $0.paper = paper
            $0.pages = nil
        }
    }

    /// The sheet's size, and how much bigger than normal everything on it is.
    var sheet: (size: CGSize, scale: CGFloat) {
        state.withLock { state in
            let size = state.paper?.size ?? .zero
            return (CGSize(width: size.width * state.scale, height: size.height * state.scale), state.scale)
        }
    }

    var pages: PrintedPages? {
        state.withLock { state in
            guard let paper = state.paper else { return nil }
            if state.pages == nil { state.pages = layout.pages(on: paper, options: state.options) }
            return state.pages
        }
    }
}

extension PrintPaper {
    /// The paper that the print panel is set to. If the text is scaled, this is the paper in the
    /// text's own points.
    init(_ info: NSPrintInfo) {
        let size = info.paperSize, area = info.imageablePageBounds
        let scale = info.textScale
        self.init(
            size: CGSize(width: size.width / scale, height: size.height / scale),
            margins: Edges(
                top: info.topMargin / scale, left: info.leftMargin / scale,
                bottom: info.bottomMargin / scale, right: info.rightMargin / scale
            ),
            unprintable: Edges(
                top: max(0, size.height - area.maxY) / scale, left: max(0, area.minX) / scale,
                bottom: max(0, area.minY) / scale, right: max(0, size.width - area.maxX) / scale
            )
        )
    }
}

private extension NSPrintInfo {
    var textScale: CGFloat { scalingFactor > 0 ? scalingFactor : 1 }
}

/// Gives AppKit the pages. Each one is the whole sheet, because the header and the footer are in
/// the margins. This is never in a window.
final class PrintView: NSView {
    /// How far the pages are from each other in the view. More than any sheet.
    private nonisolated static let distance: CGFloat = 100_000

    private let job: PrintJob
    /// Has the paper that the print panel is set to. Only `printInfo` is read, and AppKit doesn't
    /// change that while it asks for pages.
    private nonisolated(unsafe) weak var operation: NSPrintOperation?

    init(job: PrintJob) {
        self.job = job
        super.init(frame: NSRect(x: 0, y: 0, width: Self.distance, height: Self.distance * 100_000))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used") }

    /// An operation that prints `job`. `info` has the paper to begin with.
    static func operation(printing job: PrintJob, name: String, info: NSPrintInfo) -> NSPrintOperation {
        let view = PrintView(job: job)
        let operation = NSPrintOperation(view: view, printInfo: info)
        view.operation = operation
        operation.jobTitle = name
        // A long note takes a while, and the window goes on meanwhile.
        operation.canSpawnSeparateThread = true
        return operation
    }

    override nonisolated var isFlipped: Bool { true }

    // MARK: Pages. AppKit asks for them on the thread that prints.

    override nonisolated func knowsPageRange(_ range: NSRangePointer) -> Bool {
        // The class belongs to the main thread for Swift, but AppKit itself uses it on this one.
        if let info = (operation as NSObject?)?.value(forKey: "printInfo") as? NSPrintInfo {
            job.use(info)
        }
        range.pointee = NSRange(location: 1, length: job.pages?.count ?? 1)
        return true
    }

    override nonisolated func rectForPage(_ page: Int) -> NSRect {
        NSRect(origin: CGPoint(x: 0, y: CGFloat(page - 1) * Self.distance), size: job.sheet.size)
    }

    /// The margins are in the page already.
    override nonisolated func locationOfPrintRect(_ rect: NSRect) -> NSPoint { .zero }

    override nonisolated func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let page = Int(dirtyRect.midY / Self.distance)
        context.saveGState()
        context.translateBy(x: 0, y: CGFloat(page) * Self.distance)
        // AppKit scales only views that leave the pages to it.
        let scale = job.sheet.scale
        context.scaleBy(x: scale, y: scale)
        job.pages?.draw(page, in: context)
        context.restoreGState()
    }
}
