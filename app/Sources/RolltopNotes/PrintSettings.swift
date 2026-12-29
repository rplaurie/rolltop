import Foundation
import Observation
import RolltopEditor

/// What the user chose in the print panel last, saved in `UserDefaults`.
@MainActor
@Observable
public final class PrintSettings {
    private enum Key {
        static let title = "printTitle"
        static let hasPageNumbers = "printPageNumbers"
        static let numberAlignment = "printPageNumberAlignment"
        static let numberEdge = "printPageNumberEdge"
    }

    public var options: PrintOptions {
        didSet {
            guard options != oldValue else { return }
            defaults.set(options.title.rawValue, forKey: Key.title)
            defaults.set(options.hasPageNumbers, forKey: Key.hasPageNumbers)
            defaults.set(options.numberAlignment.rawValue, forKey: Key.numberAlignment)
            defaults.set(options.numberEdge.rawValue, forKey: Key.numberEdge)
            onChange(options)
        }
    }
    /// The print panel that is open.
    @ObservationIgnored public var onChange: (PrintOptions) -> Void = { _ in }

    @ObservationIgnored private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func saved<Value: RawRepresentable<String>>(_ key: String, or standard: Value) -> Value {
            defaults.string(forKey: key).flatMap { Value(rawValue: $0) } ?? standard
        }
        let standard = PrintOptions()
        options = PrintOptions(
            title: saved(Key.title, or: standard.title),
            hasPageNumbers: defaults.object(forKey: Key.hasPageNumbers) as? Bool ?? standard.hasPageNumbers,
            numberAlignment: saved(Key.numberAlignment, or: standard.numberAlignment),
            numberEdge: saved(Key.numberEdge, or: standard.numberEdge)
        )
    }
}
