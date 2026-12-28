import AppKit
import Observation
import RolltopEditor

/// Light, dark, or whatever macOS is set to. The raw values are saved in the
/// user's settings, so don't change them.
public enum Theme: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    public var id: Self { self }

    /// The appearance for the whole app. Nil follows the system.
    var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// The font, text size and theme, saved in `UserDefaults`.
@MainActor
@Observable
public final class AppearanceSettings {
    public static let textSizes: ClosedRange<Double> = 12...28
    public static let standardTextSize: Double = 17

    private enum Key {
        static let font = "editorFont"
        static let textSize = "editorTextSize"
        static let theme = "theme"
    }

    public var font: EditorFont {
        didSet {
            guard font != oldValue else { return }
            defaults.set(font.rawValue, forKey: Key.font)
            updateStyle()
        }
    }

    /// In points. Always a whole number in `textSizes`.
    public var textSize: Double {
        didSet {
            let valid = Self.validTextSize(textSize)
            if valid != textSize { textSize = valid }
            guard textSize != oldValue else { return }
            defaults.set(textSize, forKey: Key.textSize)
            updateStyle()
        }
    }

    public var theme: Theme {
        didSet {
            guard theme != oldValue else { return }
            defaults.set(theme.rawValue, forKey: Key.theme)
            applyTheme()
        }
    }

    /// The editor's look with the chosen font and size. The theme isn't part of
    /// it: the colours follow the app's appearance by themselves.
    public private(set) var editorStyle: EditorStyle

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let setAppearance: (NSAppearance?) -> Void

    public init(
        defaults: UserDefaults = .standard,
        setAppearance: @escaping (NSAppearance?) -> Void = { NSApplication.shared.appearance = $0 }
    ) {
        self.defaults = defaults
        self.setAppearance = setAppearance
        let font = defaults.string(forKey: Key.font).flatMap(EditorFont.init) ?? .standard
        let textSize = (defaults.object(forKey: Key.textSize) as? Double).map(Self.validTextSize) ?? Self.standardTextSize
        self.font = font
        self.textSize = textSize
        theme = defaults.string(forKey: Key.theme).flatMap(Theme.init) ?? .system
        editorStyle = EditorStyle(typeface: font, textSize: textSize)
    }

    /// Gives every window, menu and alert the chosen theme. Call at launch; after
    /// that, changing `theme` does it.
    public func applyTheme() {
        setAppearance(theme.appearance)
    }

    private func updateStyle() {
        editorStyle = EditorStyle(typeface: font, textSize: textSize)
    }

    private static func validTextSize(_ size: Double) -> Double {
        guard size.isFinite else { return standardTextSize }
        return min(max(size.rounded(), textSizes.lowerBound), textSizes.upperBound)
    }
}
