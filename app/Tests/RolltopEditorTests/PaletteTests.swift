import AppKit
import RolltopEditor
import Testing

/// WCAG contrast of the text colours in both themes.
@Suite struct PaletteTests {
    private static let backgrounds: [(String, NSColor)] = [
        ("paper", Palette.paper), ("selection", Palette.selection), ("sidebar", Palette.sidebar), ("panel", Palette.panel),
    ]

    /// Also with macOS's setting for more contrast.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua])
    func textIsReadable(theme: NSAppearance.Name) throws {
        for (name, background) in Self.backgrounds + [("warning", Palette.warning)] {
            // 7:1 is WCAG AAA, 4.5:1 is AA.
            #expect(try contrast(Palette.text, on: background, theme) >= 7, "text on \(name)")
        }
        for (name, background) in Self.backgrounds {
            #expect(try contrast(Palette.secondaryText, on: background, theme) >= 4.5, "secondary text on \(name)")
            // The system's own text colour, which the sidebar's plain labels use.
            #expect(try contrast(.labelColor, on: background, theme) >= 7, "label on \(name)")
        }
        #expect(try contrast(Palette.syntax, on: Palette.paper, theme) >= 4.5)
        #expect(try contrast(Palette.link, on: Palette.paper, theme) >= 4.5)
        #expect(try contrast(.white, on: Palette.badge, theme) >= 4.5)
    }

    /// Code has its background over the paper, or over the highlight of selected text.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func codeIsReadableAndSetApart(theme: NSAppearance.Name) throws {
        for below in [Palette.paper, Palette.selection] {
            let background = try components(Palette.code, theme, over: components(below, theme))
            for (color, least) in [(Palette.text, 7), (Palette.secondaryText, 4), (Palette.link, 4)] as [(NSColor, Double)] {
                #expect(try contrast(luminance(components(color, theme)), luminance(background)) >= least)
            }
            #expect(try contrast(luminance(background), luminance(components(below, theme))) > 1.05)
        }
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func syntaxMarksAreDimmerThanText(theme: NSAppearance.Name) throws {
        let syntax = try contrast(Palette.syntax, on: Palette.paper, theme)
        #expect(try contrast(Palette.text, on: Palette.paper, theme) > 2 * syntax)
    }

    @Test func themesArePaperAndSoftDark() throws {
        let light = try components(Palette.paper, .aqua)
        #expect(light.min()! > 0.9)
        #expect(light != [1, 1, 1])
        // Warm: more red than blue.
        #expect(light[0] > light[2])
        let dark = try components(Palette.paper, .darkAqua)
        #expect(dark.max()! < 0.2)
        #expect(dark.min()! > 0.05)
        #expect(dark[0] > dark[2])
    }

    private func contrast(_ text: NSColor, on background: NSColor, _ theme: NSAppearance.Name) throws -> Double {
        let back = try components(background, theme)
        let front = try components(text, theme, over: back)
        return contrast(luminance(front), luminance(back))
    }

    private func contrast(_ a: Double, _ b: Double) -> Double {
        (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// Red, green and blue in sRGB, blended onto `background` if translucent.
    private func components(_ color: NSColor, _ theme: NSAppearance.Name, over background: [Double] = [0, 0, 0]) throws -> [Double] {
        var resolved: NSColor?
        try #require(NSAppearance(named: theme)).performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB)
        }
        let rgb = try #require(resolved)
        let alpha = Double(rgb.alphaComponent)
        return zip([rgb.redComponent, rgb.greenComponent, rgb.blueComponent], background).map {
            Double($0) * alpha + $1 * (1 - alpha)
        }
    }

    private func luminance(_ rgb: [Double]) -> Double {
        let linear = rgb.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }
}
