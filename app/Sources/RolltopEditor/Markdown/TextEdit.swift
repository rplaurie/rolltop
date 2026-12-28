import Foundation

/// One replacement in a document, plus where the selection goes afterwards.
/// Ranges are UTF-16. `range` is in the document before the edit; `selection`
/// is in the document after it.
public struct TextEdit: Equatable, Sendable {
    public var range: NSRange
    public var replacement: String
    public var selection: NSRange

    public init(range: NSRange, replacement: String, selection: NSRange) {
        self.range = range
        self.replacement = replacement
        self.selection = selection
    }

    public func applied(to text: String) -> String {
        (text as NSString).replacingCharacters(in: range, with: replacement)
    }
}

/// Several non-overlapping replacements merged into one `TextEdit`, so the
/// view applies them as a single undoable change.
struct EditBuilder {
    struct Part {
        var range: NSRange
        var replacement: String
    }

    let text: NSString
    private(set) var parts: [Part] = []

    init(_ text: NSString) {
        self.text = text
    }

    var isEmpty: Bool { parts.isEmpty }

    mutating func replace(_ range: NSRange, with replacement: String) {
        if range.length == 0 && replacement.isEmpty { return }
        if range.length > 0, text.substring(with: range).isIdentical(to: replacement) { return }
        parts.append(Part(range: range, replacement: replacement))
    }

    mutating func insert(_ string: String, at location: Int) {
        replace(NSRange(location: location, length: 0), with: string)
    }

    private var sorted: [Part] {
        parts.sorted { a, b in
            a.range.location != b.range.location ? a.range.location < b.range.location : a.range.length < b.range.length
        }
    }

    /// Maps a location in the original text to the edited text. Insertions at
    /// `location` push it forward when `afterInsertions` is true. A location
    /// strictly inside a replaced range goes to the end of its replacement.
    func map(_ location: Int, afterInsertions: Bool = true) -> Int {
        var delta = 0
        for part in sorted {
            let end = NSMaxRange(part.range)
            let length = (part.replacement as NSString).length
            if part.range.length == 0 {
                if part.range.location < location || (part.range.location == location && afterInsertions) {
                    delta += length
                }
            } else if end <= location {
                delta += length - part.range.length
            } else if part.range.location < location {
                return part.range.location + delta + length
            }
        }
        return location + delta
    }

    func build(selection: NSRange) -> TextEdit? {
        let parts = sorted
        guard let first = parts.first else { return nil }
        let start = first.range.location
        let end = parts.map { NSMaxRange($0.range) }.max()!
        var replacement = ""
        var cursor = start
        for part in parts {
            replacement += text.substring(with: NSRange(location: cursor, length: part.range.location - cursor))
            replacement += part.replacement
            cursor = NSMaxRange(part.range)
        }
        replacement += text.substring(with: NSRange(location: cursor, length: end - cursor))
        return TextEdit(range: NSRange(location: start, length: end - start), replacement: replacement, selection: selection)
    }
}

extension NSRange {
    func contains(_ other: NSRange) -> Bool {
        other.location >= location && NSMaxRange(other) <= NSMaxRange(self)
    }

    func clamp(_ position: Int) -> Int {
        Swift.min(Swift.max(position, location), NSMaxRange(self))
    }
}
