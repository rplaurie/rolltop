import AppKit
import CoreText

/// The writing fonts bundled with the app. The raw values are saved in the
/// user's settings, so don't change them.
public enum EditorFont: String, CaseIterable, Identifiable, Sendable {
    case sourceSerif = "source-serif-4"
    case inter = "inter"
    case plexSans = "ibm-plex-sans"
    case plexMono = "ibm-plex-mono"

    public static let standard = EditorFont.sourceSerif

    public var id: Self { self }

    public var name: String {
        switch self {
        case .sourceSerif: "Source Serif 4"
        case .inter: "Inter"
        case .plexSans: "IBM Plex Sans"
        case .plexMono: "IBM Plex Mono"
        }
    }

    /// The styles each family ships as real faces.
    enum Face: CaseIterable, Sendable {
        case regular, italic, bold, boldItalic

        init(bold: Bool, italic: Bool) {
            self = bold ? (italic ? .boldItalic : .bold) : (italic ? .italic : .regular)
        }

        var isBold: Bool { self == .bold || self == .boldItalic }
        var isItalic: Bool { self == .italic || self == .boldItalic }
    }

    private var folder: String {
        switch self {
        case .sourceSerif: "SourceSerif4"
        case .inter: "Inter"
        case .plexSans: "IBMPlexSans"
        case .plexMono: "IBMPlexMono"
        }
    }

    private func fileName(_ face: Face) -> String {
        let style = switch face {
        case .regular: "Regular"
        case .italic: self == .sourceSerif ? "It" : "Italic"
        case .bold: "Bold"
        case .boldItalic: self == .sourceSerif ? "BoldIt" : "BoldItalic"
        }
        return "\(folder)-\(style).\(self == .inter ? "ttf" : "otf")"
    }

    func url(_ face: Face) -> URL {
        EditorResources.bundle.bundleURL.appending(path: "Fonts/\(folder)/\(fileName(face))")
    }

    /// `face` at `size`, or the system font if the bundled file can't be read.
    func font(_ face: Face = .regular, size: CGFloat) -> NSFont {
        guard let descriptor = Self.descriptors[url(face)] else {
            return .systemFont(ofSize: size, weight: face.isBold ? .bold : .regular)
        }
        return CTFontCreateWithFontDescriptor(descriptor, size, nil) as NSFont
    }

    /// The regular face, for showing the font's name in a list of fonts.
    public func sample(size: CGFloat) -> NSFont { font(size: size) }

    // Fonts are made from the bundled files, not looked up by name, so another
    // version of the same font installed on the Mac is never used instead.
    // Written once, and descriptors never change.
    nonisolated(unsafe) private static let descriptors: [URL: CTFontDescriptor] = {
        var result: [URL: CTFontDescriptor] = [:]
        for url in files {
            let found = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor]
            result[url] = found?.first
        }
        return result
    }()

    static var files: [URL] {
        allCases.flatMap { font in Face.allCases.map { font.url($0) } }
    }

    /// Makes the bundled fonts available to the whole app by name. Call at launch.
    public static func registerAll() {
        // Fails for a font that is already registered, which is fine.
        CTFontManagerRegisterFontURLs(files as CFArray, .process, true, nil)
    }
}
