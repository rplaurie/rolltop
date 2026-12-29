import AppKit

/// How the editor looks. The editor restyles when it changes.
public struct EditorStyle: Equatable {
    /// The family that the body, headings, bold and italic come from.
    public let typeface: EditorFont
    /// The body text's size in points.
    public let textSize: CGFloat
    public var textColor: NSColor
    /// Bullets and the numbers of a list.
    public var syntaxColor: NSColor
    public var quoteColor: NSColor
    public var quoteBarColor: NSColor
    public var ruleColor: NSColor
    public var codeBackgroundColor: NSColor
    public var linkColor: NSColor
    /// The line under links. Softer than the line under underlined text, which
    /// has the colour of the text, so the two differ in more than the text colour.
    public var linkUnderlineColor: NSColor
    public var backgroundColor: NSColor
    /// Heading sizes as multiples of the body size, for levels 1 to 3.
    public var headingScales: [CGFloat]
    /// The distance between lines, as a multiple of the text size. It's the same
    /// for every font, whatever line height the font itself asks for.
    public var lineHeight: CGFloat
    /// Space after each paragraph, as a multiple of the body size.
    public var paragraphSpacing: CGFloat
    /// The text column's width, in average characters of the body font.
    public var columnWidth: CGFloat
    public var minimumHorizontalInset: CGFloat
    public var verticalInset: CGFloat

    let bodyFont: NSFont
    /// The width of an average character of the body font.
    let averageCharacterWidth: CGFloat

    public init(
        typeface: EditorFont = .standard,
        textSize: CGFloat = 17,
        textColor: NSColor = Palette.text,
        syntaxColor: NSColor = Palette.syntax,
        quoteColor: NSColor = Palette.secondaryText,
        quoteBarColor: NSColor = Palette.line,
        ruleColor: NSColor = Palette.line,
        codeBackgroundColor: NSColor = Palette.code,
        linkColor: NSColor = Palette.link,
        linkUnderlineColor: NSColor = Palette.linkUnderline,
        backgroundColor: NSColor = Palette.paper,
        headingScales: [CGFloat] = [1.6, 1.3, 1.12],
        lineHeight: CGFloat = 1.65,
        paragraphSpacing: CGFloat = 0.15,
        columnWidth: CGFloat = 70,
        minimumHorizontalInset: CGFloat = 24,
        verticalInset: CGFloat = 48
    ) {
        self.typeface = typeface
        self.textSize = textSize
        self.textColor = textColor
        self.syntaxColor = syntaxColor
        self.quoteColor = quoteColor
        self.quoteBarColor = quoteBarColor
        self.ruleColor = ruleColor
        self.codeBackgroundColor = codeBackgroundColor
        self.linkColor = linkColor
        self.linkUnderlineColor = linkUnderlineColor
        self.backgroundColor = backgroundColor
        self.headingScales = headingScales
        self.lineHeight = lineHeight
        self.paragraphSpacing = paragraphSpacing
        self.columnWidth = columnWidth
        self.minimumHorizontalInset = minimumHorizontalInset
        self.verticalInset = verticalInset
        bodyFont = typeface.font(size: textSize)
        let sample = "abcdefghijklmnopqrstuvwxyz abcdefghijklmnopqrstuvwxyz " as NSString
        averageCharacterWidth = sample.size(withAttributes: [.font: bodyFont]).width / CGFloat(sample.length)
    }

    public static var standard: EditorStyle { EditorStyle() }

    /// The font for a heading of `level`. From 4 on, they are as large as the text.
    public func headingFont(level: Int) -> NSFont {
        let scale = headingScales.indices.contains(level - 1) ? headingScales[level - 1] : 1
        return typeface.font(.bold, size: (textSize * scale).rounded())
    }

    /// `font`, one of this style's fonts, made bold or italic as well.
    func font(_ font: NSFont, bold: Bool = false, italic: Bool = false) -> NSFont {
        // By name: not every font file declares its symbolic traits.
        let current = EditorFont.Face.allCases.first {
            typeface.font($0, size: font.pointSize).fontName == font.fontName
        } ?? .regular
        let face = EditorFont.Face(bold: bold || current.isBold, italic: italic || current.isItalic)
        return typeface.font(face, size: font.pointSize)
    }

    /// Code is set in the monospaced font whatever the text's is. That looks larger than others.
    private static let codeScale: CGFloat = 0.88

    var codeFont: NSFont { codeFont(for: bodyFont) }

    /// The font for code between text in `font`.
    func codeFont(for font: NSFont, bold: Bool = false, italic: Bool = false) -> NSFont {
        let size = typeface == .plexMono ? font.pointSize : (font.pointSize * Self.codeScale * 2).rounded() / 2
        return EditorFont.plexMono.font(EditorFont.Face(bold: bold, italic: italic), size: size)
    }

    /// Lines of code are a bit closer than others.
    var codeLineHeightMultiple: CGFloat {
        let font = codeFont
        let natural = font.ascender - font.descender + font.leading
        return natural > 0 ? min(lineHeight, 1.5) * textSize * Self.codeScale / natural : 1
    }

    /// What TextKit multiplies the font's own line height by to get `lineHeight`.
    var lineHeightMultiple: CGFloat {
        let natural = bodyFont.ascender - bodyFont.descender + bodyFont.leading
        return natural > 0 ? lineHeight * textSize / natural : 1
    }

    /// The width of a full text column, in points.
    public var textWidth: CGFloat { averageCharacterWidth * columnWidth }
}
