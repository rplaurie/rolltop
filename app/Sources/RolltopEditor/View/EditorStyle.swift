import AppKit

/// How the editor looks. The fonts, themes and focus-mode work changes these
/// values; the editor restyles when they change.
public struct EditorStyle: Equatable {
    /// The body font. Headings, bold and italic derive from it.
    public var bodyFont: NSFont
    public var textColor: NSColor
    /// Markdown syntax marks: `#`, `**`, `[`, `](url)`, list markers.
    public var syntaxColor: NSColor
    public var linkColor: NSColor
    public var backgroundColor: NSColor
    /// Heading sizes as multiples of the body size, for levels 1 to 3.
    public var headingScales: [CGFloat]
    public var lineHeightMultiple: CGFloat
    /// Space after each paragraph, as a multiple of the body size.
    public var paragraphSpacing: CGFloat
    /// The text column's width, in average characters of the body font.
    public var columnWidth: CGFloat
    public var minimumHorizontalInset: CGFloat
    public var verticalInset: CGFloat

    public init(
        bodyFont: NSFont = EditorStyle.serifSystemFont(ofSize: 17),
        textColor: NSColor = .textColor,
        syntaxColor: NSColor = .tertiaryLabelColor,
        linkColor: NSColor = .linkColor,
        backgroundColor: NSColor = .textBackgroundColor,
        headingScales: [CGFloat] = [1.6, 1.3, 1.12],
        lineHeightMultiple: CGFloat = 1.4,
        paragraphSpacing: CGFloat = 0.15,
        columnWidth: CGFloat = 70,
        minimumHorizontalInset: CGFloat = 24,
        verticalInset: CGFloat = 48
    ) {
        self.bodyFont = bodyFont
        self.textColor = textColor
        self.syntaxColor = syntaxColor
        self.linkColor = linkColor
        self.backgroundColor = backgroundColor
        self.headingScales = headingScales
        self.lineHeightMultiple = lineHeightMultiple
        self.paragraphSpacing = paragraphSpacing
        self.columnWidth = columnWidth
        self.minimumHorizontalInset = minimumHorizontalInset
        self.verticalInset = verticalInset
    }

    public static var standard: EditorStyle { EditorStyle() }

    /// The system serif (New York), until the bundled fonts arrive.
    public static func serifSystemFont(ofSize size: CGFloat) -> NSFont {
        let system = NSFont.systemFont(ofSize: size)
        guard let descriptor = system.fontDescriptor.withDesign(.serif) else { return system }
        return NSFont(descriptor: descriptor, size: size) ?? system
    }

    /// The font for a heading of `level` (1 to 3).
    public func headingFont(level: Int) -> NSFont {
        let scale = headingScales.indices.contains(level - 1) ? headingScales[level - 1] : 1
        let size = (bodyFont.pointSize * scale).rounded()
        let sized = NSFont(descriptor: bodyFont.fontDescriptor, size: size) ?? bodyFont
        return Self.font(sized, adding: .bold)
    }

    /// `font` with `traits` added, or `font` when the family lacks them.
    static func font(_ font: NSFont, adding traits: NSFontDescriptor.SymbolicTraits) -> NSFont {
        let combined = font.fontDescriptor.symbolicTraits.union(traits)
        let descriptor = font.fontDescriptor.withSymbolicTraits(combined)
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }

    /// The width of an average character of the body font.
    var averageCharacterWidth: CGFloat {
        let sample = "abcdefghijklmnopqrstuvwxyz abcdefghijklmnopqrstuvwxyz " as NSString
        return sample.size(withAttributes: [.font: bodyFont]).width / CGFloat(sample.length)
    }
}
