import AppKit

/// The app's colours. Each one follows the light or dark appearance of the view
/// it's drawn in. PaletteTests checks their contrast.
public enum Palette {
    /// Behind the text and the note list: warm paper, or a soft dark.
    public static let paper = color("paper", light: 0xFBF8F1, dark: 0x211F1C)
    /// Behind the note list's highlighted row.
    public static let selection = color("selection", light: 0xF0E9DA, dark: 0x302C27)
    /// Behind the sidebar.
    public static let sidebar = color("sidebar", light: 0xF0EBDF, dark: 0x191715)
    /// Behind the emoji list and other small panels.
    public static let panel = color("panel", light: 0xFFFDF8, dark: 0x2B2825)
    /// Behind a warning.
    public static let warning = color("warning", light: 0xF7E3BF, dark: 0x4A3719)
    /// Thin lines around panels.
    public static let line = color("line", light: 0xDDD5C5, dark: 0x403B35)

    /// Behind code. See-through, because it's drawn over the highlight of selected text.
    public static let code = color("code", light: 0x8C6A14, dark: 0xE6DFD3, alpha: (light: 0.1, dark: 0.07))

    public static let text = color("text", light: 0x2C2823, dark: 0xE6DFD3)
    /// Less important text: section titles, empty messages.
    public static let secondaryText = color("secondaryText", light: 0x655D51, dark: 0xA9A092)
    /// Bullets, the numbers of a list, and small remarks. Dimmer than the text, but still readable.
    public static let syntax = color("syntax", light: 0x7A7061, dark: 0x918878)
    public static let link = color("link", light: 0x2B5F8C, dark: 0x92B9DE)
    /// The line under a link.
    public static let linkUnderline = color("linkUnderline", light: 0xA9BCCB, dark: 0x4F6170)

    /// The dots under a misspelled word.
    public static let misspelling = color("misspelling", light: 0xD8483C, dark: 0xF07A6E)

    /// Behind the white number on the app's icon, which is the same in both themes.
    public static let badge = color("badge", light: 0x12854A, dark: 0x12854A)

    private static func color(_ name: String, light: Int, dark: Int, alpha: (light: CGFloat, dark: CGFloat) = (1, 1)) -> NSColor {
        let light = NSColor(rgb: light, alpha: alpha.light), dark = NSColor(rgb: dark, alpha: alpha.dark)
        return NSColor(name: "Rolltop.\(name)") { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }
}

private extension NSColor {
    convenience init(rgb: Int, alpha: CGFloat) {
        self.init(
            srgbRed: CGFloat(rgb >> 16 & 0xFF) / 255,
            green: CGFloat(rgb >> 8 & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: alpha
        )
    }
}
