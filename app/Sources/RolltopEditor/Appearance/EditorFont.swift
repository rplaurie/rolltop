import AppKit
import CoreText
import Synchronization

/// The writing fonts: bundled with the app, or part of macOS. The raw values are saved in the
/// user's settings, so don't change them.
public enum EditorFont: String, CaseIterable, Identifiable, Sendable {
    case sourceSerif = "source-serif-4"
    case literata = "literata"
    case newYork = "new-york"
    case charter = "charter"
    case inter = "inter"
    case plexSans = "ibm-plex-sans"
    case atkinson = "atkinson-hyperlegible-next"
    case plexMono = "ibm-plex-mono"
    case jetBrainsMono = "jetbrains-mono"
    case courierPrime = "courier-prime"
    case openDyslexic = "open-dyslexic"

    public static let standard = EditorFont.sourceSerif

    public var id: Self { self }

    public var name: String {
        switch self {
        case .sourceSerif: "Source Serif 4"
        case .literata: "Literata"
        case .newYork: "New York"
        case .charter: "Charter"
        case .inter: "Inter"
        case .plexSans: "IBM Plex Sans"
        case .atkinson: "Atkinson Hyperlegible Next"
        case .plexMono: "IBM Plex Mono"
        case .jetBrainsMono: "JetBrains Mono"
        case .courierPrime: "Courier Prime"
        case .openDyslexic: "OpenDyslexic"
        }
    }

    /// What kind of font it is, for the list in Settings.
    public enum Kind: String, CaseIterable, Sendable {
        case serif = "Serif"
        case sans = "Sans Serif"
        case monospaced = "Monospaced"
        case dyslexia = "For Dyslexia"

        public var fonts: [EditorFont] { EditorFont.allCases.filter { $0.kind == self } }
    }

    public var kind: Kind {
        switch self {
        case .sourceSerif, .literata, .newYork, .charter: .serif
        case .inter, .plexSans, .atkinson: .sans
        case .plexMono, .jetBrainsMono, .courierPrime: .monospaced
        case .openDyslexic: .dyslexia
        }
    }

    /// The styles each family ships as real faces.
    public enum Face: CaseIterable, Sendable {
        case regular, italic, bold, boldItalic

        init(bold: Bool, italic: Bool) {
            self = bold ? (italic ? .boldItalic : .bold) : (italic ? .italic : .regular)
        }

        var isBold: Bool { self == .bold || self == .boldItalic }
        var isItalic: Bool { self == .italic || self == .boldItalic }
    }

    /// The bundled family's folder and how its files are named. Nil for fonts of macOS.
    private var files: (folder: String, regular: String, italic: String, bold: String, boldItalic: String, type: String)? {
        switch self {
        case .sourceSerif: ("SourceSerif4", "Regular", "It", "Bold", "BoldIt", "otf")
        case .literata: ("Literata", "Regular", "Italic", "Bold", "BoldItalic", "ttf")
        case .inter: ("Inter", "Regular", "Italic", "Bold", "BoldItalic", "ttf")
        case .plexSans: ("IBMPlexSans", "Regular", "Italic", "Bold", "BoldItalic", "otf")
        case .atkinson: ("AtkinsonHyperlegibleNext", "Regular", "Italic", "Bold", "BoldItalic", "otf")
        case .plexMono: ("IBMPlexMono", "Regular", "Italic", "Bold", "BoldItalic", "otf")
        // Without ligatures, which would turn "->" in someone's text into an arrow.
        case .jetBrainsMono: ("JetBrainsMonoNL", "Regular", "Italic", "Bold", "BoldItalic", "ttf")
        case .courierPrime: ("CourierPrime", "Regular", "Italic", "Bold", "BoldItalic", "ttf")
        case .openDyslexic: ("OpenDyslexic", "Regular", "Italic", "Bold", "Bold-Italic", "otf")
        case .newYork, .charter: nil
        }
    }

    /// The bundled file of a face. Nil for fonts of macOS.
    func url(_ face: Face) -> URL? {
        guard let files else { return nil }
        let style = switch face {
        case .regular: files.regular
        case .italic: files.italic
        case .bold: files.bold
        case .boldItalic: files.boldItalic
        }
        return EditorResources.bundle.bundleURL.appending(path: "Fonts/\(files.folder)/\(files.folder)-\(style).\(files.type)")
    }

    /// `face` at `size`, or the system font if it can't be found.
    ///
    /// Lists ask for the same few fonts for every row, so they are kept.
    public func font(_ face: Face = .regular, size: CGFloat) -> NSFont {
        let key = FontKey(font: self, face: face, size: size)
        return Self.fonts.withLock { fonts in
            if let font = fonts[key] { return font }
            let font = makeFont(face, size: size)
            fonts[key] = font
            return font
        }
    }

    private struct FontKey: Hashable {
        let font: EditorFont
        let face: Face
        let size: CGFloat
    }

    private static let fonts = Mutex<[FontKey: NSFont]>([:])

    /// Fonts are made from the bundled files, not looked up by name, so another version of the
    /// same font installed on the Mac is never used instead. Each file is read only when it's
    /// needed, because the app opens with one font and shouldn't wait for the others.
    private func makeFont(_ face: Face, size: CGFloat) -> NSFont {
        let system = NSFont.systemFont(ofSize: size, weight: face.isBold ? .bold : .regular)
        switch self {
        case .newYork:
            guard let serif = system.fontDescriptor.withDesign(.serif) else { return system }
            let descriptor = face.isItalic ? serif.withSymbolicTraits(serif.symbolicTraits.union(.italic)) : serif
            return NSFont(descriptor: descriptor, size: size) ?? system
        case .charter:
            let name = switch face {
            case .regular: "Charter-Roman"
            case .italic: "Charter-Italic"
            case .bold: "Charter-Bold"
            case .boldItalic: "Charter-BoldItalic"
            }
            return NSFont(name: name, size: size) ?? system
        default:
            guard let url = url(face),
                  let descriptor = (CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor])?.first
            else { return system }
            return CTFontCreateWithFontDescriptor(descriptor, size, nil) as NSFont
        }
    }

    /// Measures every font's name once, so that a list of them opens at once. Most of the time
    /// goes into the first use of a font, not into making it. Call it off the main thread.
    public static func preload(size: CGFloat) {
        for font in allCases {
            let name = NSAttributedString(string: font.name, attributes: [.font: font.font(size: size)])
            _ = CTLineGetTypographicBounds(CTLineCreateWithAttributedString(name), nil, nil, nil)
        }
    }

    /// Makes the bundled fonts available to the whole app by name. The app's own text doesn't
    /// need that, so call it off the main thread: it reads all the files.
    public static func registerAll() {
        let files = allCases.flatMap { font in Face.allCases.compactMap { font.url($0) } }
        // Fails for a font that is already registered, which is fine.
        CTFontManagerRegisterFontURLs(files as CFArray, .process, true, nil)
    }
}
