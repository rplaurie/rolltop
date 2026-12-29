import AppKit

/// What shows what a row is, besides its text: a bullet or number, the bars of a quote, a rule,
/// or the background of code. Drawn, and not in the text, so the cursor can't get into it.
final class RowDecoration: NSObject {
    enum Kind: Equatable {
        case none
        case marker(String, trailing: CGFloat)
        case rule
        case code(isFirst: Bool, isLast: Bool)
    }

    let quoteDepth: Int
    let quoteStep: CGFloat
    let style: EditorStyle
    var kind = Kind.none

    init(quoteDepth: Int, quoteStep: CGFloat, style: EditorStyle) {
        self.quoteDepth = quoteDepth
        self.quoteStep = quoteStep
        self.style = style
    }

    convenience init(quoteDepth: Int, quoteStep: CGFloat, style: EditorStyle, kind: Kind) {
        self.init(quoteDepth: quoteDepth, quoteStep: quoteStep, style: style)
        self.kind = kind
    }

    var isVisible: Bool { quoteDepth > 0 || kind != .none }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? RowDecoration else { return false }
        return self === other || quoteDepth == other.quoteDepth && quoteStep == other.quoteStep && kind == other.kind && style == other.style
    }

    override var hash: Int { quoteDepth }
}

/// Lays out a row, and draws its `RowDecoration` and the marks of misspelled words.
final class RowFragment: NSTextLayoutFragment {
    var marks: SpellingMarks?

    private var decoration: RowDecoration? {
        guard let text = (textElement as? NSTextParagraph)?.attributedString, text.length > 0 else { return nil }
        return text.attribute(.rowDecoration, at: 0, effectiveRange: nil) as? RowDecoration
    }

    /// Whether this is the start of its row. A very long row has several fragments.
    private var isStart: Bool {
        guard let paragraph = textElement as? NSTextParagraph, let range = paragraph.elementRange,
              let content = textLayoutManager?.textContentManager
        else { return true }
        guard range.location.compare(content.documentRange.location) != .orderedSame,
              let before = content.location(range.location, offsetBy: -1),
              let storage = (content as? NSTextContentStorage)?.textStorage
        else { return true }
        let index = content.offset(from: content.documentRange.location, to: before)
        guard index >= 0, index < storage.length else { return true }
        let c = storage.mutableString.character(at: index)
        return c == Char.lineFeed || c == Char.carriageReturn || c == Char.paragraphSeparator
    }

    /// The width that the decoration can use, in the fragment's coordinates.
    private var column: (left: CGFloat, width: CGFloat) {
        let container = textLayoutManager?.textContainer
        let padding = container?.lineFragmentPadding ?? 0
        return (padding - layoutFragmentFrame.minX, max(0, (container?.size.width ?? 0) - 2 * padding))
    }

    override var renderingSurfaceBounds: CGRect {
        guard decoration != nil else { return super.renderingSurfaceBounds }
        let column = column
        return super.renderingSurfaceBounds.union(CGRect(
            x: column.left - 8, y: -1, width: column.width + 16, height: layoutFragmentFrame.height + 2
        ))
    }

    override func draw(at point: CGPoint, in context: CGContext) {
        if let decoration {
            context.saveGState()
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            draw(decoration, at: point)
            NSGraphicsContext.restoreGraphicsState()
            context.restoreGState()
        }
        super.draw(at: point, in: context)
        drawMarks(at: point, in: context)
    }

    /// A dotted line below each misspelled word. Each dot is a square without its corners, made of
    /// two rectangles. Stroking a line of round dots takes over a hundred times longer, and a
    /// paragraph is drawn again with each key press.
    private func drawMarks(at point: CGPoint, in context: CGContext) {
        guard let marks, !marks.words.isEmpty, let content = textLayoutManager?.textContentManager else { return }
        let start = content.offset(from: content.documentRange.location, to: rangeInElement.location)
        var dots: [CGRect] = []
        for line in textLineFragments {
            let range = NSRange(location: start + line.characterRange.location, length: line.characterRange.length)
            let bounds = line.typographicBounds
            // Just below the letters, also if the font is larger.
            let y = (point.y + bounds.minY + line.glyphOrigin.y).rounded() + 2
            for word in marks.words(in: range) {
                let shown = NSIntersectionRange(word, range)
                let ends = [shown.location, NSMaxRange(shown)].map { point.x + bounds.minX + line.locationForCharacter(at: $0 - start).x }
                // At whole and half points, which are sharp.
                let left = (min(ends[0], ends[1]) * 2).rounded() / 2
                for x in stride(from: left, through: max(ends[0], ends[1]) - 2.5, by: 4.5) {
                    dots.append(CGRect(x: x, y: y + 0.5, width: 2.5, height: 1.5))
                    dots.append(CGRect(x: x + 0.5, y: y, width: 1.5, height: 2.5))
                }
            }
        }
        guard !dots.isEmpty else { return }
        context.saveGState()
        context.setFillColor(Palette.misspelling.cgColor)
        context.fill(dots)
        context.restoreGState()
    }

    private func draw(_ decoration: RowDecoration, at point: CGPoint) {
        let style = decoration.style
        let column = column
        let left = point.x + column.left
        // The lines without the space around the paragraph. The last fragment can have an empty
        // line of the next row in it.
        let lines = textLineFragments.filter { $0.characterRange.length > 0 }
        guard let first = lines.first, let last = lines.last else { return }
        let top = point.y + first.typographicBounds.minY, bottom = point.y + last.typographicBounds.maxY

        for level in 0..<decoration.quoteDepth {
            style.quoteBarColor.setFill()
            // Up to the next row, so that the bars of a quote join.
            let start = point.y.rounded(.down), end = max(bottom, point.y + layoutFragmentFrame.height).rounded(.up)
            NSRect(x: left + CGFloat(level) * decoration.quoteStep, y: start, width: 3, height: end - start).fill()
        }

        switch decoration.kind {
        case .none:
            break
        case .rule:
            style.ruleColor.setFill()
            let x = left + CGFloat(decoration.quoteDepth) * decoration.quoteStep
            NSRect(x: x, y: ((top + bottom) / 2).rounded(), width: max(0, left + column.width - x), height: 1).fill()
        case .marker(let marker, let trailing):
            guard isStart else { return }
            let attributes: [NSAttributedString.Key: Any] = [.font: style.bodyFont, .foregroundColor: style.syntaxColor]
            let text = marker as NSString
            let line = first.typographicBounds
            // The baseline of the text, whatever fonts are in its line.
            let baseline = point.y + line.minY + first.glyphOrigin.y
            text.draw(
                at: NSPoint(
                    x: point.x + line.minX - trailing - text.size(withAttributes: attributes).width, y: baseline - style.bodyFont.ascender
                ),
                withAttributes: attributes
            )
        case .code(let isFirst, let isLast):
            style.codeBackgroundColor.setFill()
            let isEnd = isLast && !textContinues
            let padding = (style.textSize * 0.35).rounded()
            // Rows meet at whole points. Otherwise there would be a line between them.
            let start = (isFirst && isStart ? top - padding : point.y).rounded()
            // The lines have their own space only above the text.
            let end = (isEnd ? bottom + style.textSize * 0.55 : point.y + layoutFragmentFrame.height).rounded()
            // Beside the bars of a quote.
            let x = left + CGFloat(decoration.quoteDepth) * decoration.quoteStep
            let rect = NSRect(x: x, y: start, width: max(0, left + column.width - x), height: end - start)
            let radius: CGFloat = 6
            // Rounded only at the start and the end of the block.
            var shape = rect
            if !(isFirst && isStart) { shape.origin.y -= 2 * radius; shape.size.height += 2 * radius }
            if !isEnd { shape.size.height += 2 * radius }
            NSGraphicsContext.saveGraphicsState()
            rect.clip()
            NSBezierPath(roundedRect: shape, xRadius: radius, yRadius: radius).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// Whether another fragment has more of the same row.
    private var textContinues: Bool {
        guard let paragraph = textElement as? NSTextParagraph, let content = textLayoutManager?.textContentManager,
              let storage = (content as? NSTextContentStorage)?.textStorage, let end = paragraph.elementRange?.endLocation
        else { return false }
        let index = content.offset(from: content.documentRange.location, to: end)
        guard index > 0, index < storage.length else { return false }
        let c = storage.mutableString.character(at: index - 1)
        return !(c == Char.lineFeed || c == Char.carriageReturn || c == Char.paragraphSeparator)
    }
}

/// Makes a `RowFragment` for each row.
final class RowLayout: NSObject, NSTextLayoutManagerDelegate {
    let marks = SpellingMarks()

    func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager, textLayoutFragmentFor location: NSTextLocation, in textElement: NSTextElement
    ) -> NSTextLayoutFragment {
        let fragment = RowFragment(textElement: textElement, range: textElement.elementRange)
        fragment.marks = marks
        return fragment
    }
}
