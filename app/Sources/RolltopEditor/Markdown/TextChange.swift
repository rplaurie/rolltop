import Foundation

/// The difference between two versions of a text, line by line, as a single edit.
/// It says where every place in the old text is in the new one.
struct TextChange {
    /// Comparing more lines than this could take noticeable time. They count as one
    /// change then.
    private static let mostLines = 4000

    private let old: NSString
    private var builder: EditBuilder

    init(from old: String, to new: String) {
        self.old = old as NSString
        builder = EditBuilder(self.old)
        var before = Self.lines(of: self.old)[...], after = Self.lines(of: new as NSString)[...]
        var start = 0
        while let line = before.first, line == after.first {
            start += line.length
            before.removeFirst()
            after.removeFirst()
        }
        while let line = before.last, line == after.last {
            before.removeLast()
            after.removeLast()
        }
        for (removed, inserted) in Self.changes(from: Array(before), to: Array(after)) {
            let location = start + before.prefix(removed.lowerBound).reduce(0) { $0 + $1.length }
            replace(
                before.dropFirst(removed.lowerBound).prefix(removed.count).map(\.text).joined(), at: location,
                with: after.dropFirst(inserted.lowerBound).prefix(inserted.count).map(\.text).joined()
            )
        }
    }

    /// Nil if the texts are the same. The selection stays on the text it was on.
    func edit(keeping selection: NSRange) -> TextEdit? {
        let start = map(selection.location)
        // Text that was added at the end of the selection isn't part of it.
        let end = selection.length == 0 ? start : max(start, builder.map(NSMaxRange(selection), afterInsertions: false))
        return builder.build(selection: NSRange(location: start, length: end - start))
    }

    /// Where a place in the old text is in the new one. It moves with the text after it,
    /// except that the end stays where it is when text is added there.
    func map(_ location: Int) -> Int {
        builder.map(location, afterInsertions: location < old.length)
    }

    /// Leaves out what the two have in common at the start and the end.
    private mutating func replace(_ removed: String, at location: Int, with inserted: String) {
        let removed = removed as NSString, inserted = inserted as NSString
        let shorter = min(removed.length, inserted.length)
        var start = 0
        while start < shorter, removed.character(at: start) == inserted.character(at: start) { start += 1 }
        // Never between the halves of an emoji.
        if start > 0, UTF16.isLeadSurrogate(removed.character(at: start - 1)) { start -= 1 }
        var end = 0
        while end < shorter - start,
              removed.character(at: removed.length - 1 - end) == inserted.character(at: inserted.length - 1 - end) { end += 1 }
        if end > 0, UTF16.isTrailSurrogate(removed.character(at: removed.length - end)) { end -= 1 }
        builder.replace(
            NSRange(location: location + start, length: removed.length - start - end),
            with: inserted.substring(with: NSRange(location: start, length: inserted.length - start - end))
        )
    }

    /// The ranges of lines that differ, in order.
    private static func changes(from old: [Line], to new: [Line]) -> [(removed: Range<Int>, inserted: Range<Int>)] {
        guard old.count + new.count <= mostLines else { return [(old.indices, new.indices)] }
        var removed = IndexSet(), inserted = IndexSet()
        for change in new.difference(from: old) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var changes: [(removed: Range<Int>, inserted: Range<Int>)] = []
        var i = 0, j = 0
        while i < old.count || j < new.count {
            let start = (i, j)
            while removed.contains(i) { i += 1 }
            while inserted.contains(j) { j += 1 }
            if start == (i, j) {
                i += 1
                j += 1
            } else {
                changes.append((start.0..<i, start.1..<j))
            }
        }
        return changes
    }

    /// A line with its line break. Two are equal only if they have the same characters in
    /// UTF-16, unlike Swift strings.
    private struct Line: Equatable {
        let text: String
        let length: Int

        static func == (a: Line, b: Line) -> Bool { a.length == b.length && a.text.isIdentical(to: b.text) }
    }

    private static func lines(of text: NSString) -> [Line] {
        var lines: [Line] = []
        var start = 0
        while start < text.length {
            let range = text.lineRange(for: NSRange(location: start, length: 0))
            lines.append(Line(text: text.substring(with: range), length: range.length))
            start = NSMaxRange(range)
        }
        return lines
    }
}

extension String {
    /// Whether both have the same bytes. `==` also accepts "é" for "e" with an accent
    /// after it, but the vault doesn't.
    ///
    /// This is quick for Swift's own strings, also long ones. It's slow for one that AppKit
    /// made, such as `NSTextView.string`. `MarkdownTextView.nativeText` is quick.
    public func isIdentical(to other: String) -> Bool {
        let result = utf8.withContiguousStorageIfAvailable { a in
            other.utf8.withContiguousStorageIfAvailable { b in
                guard a.count == b.count else { return false }
                guard let start = a.baseAddress, let otherStart = b.baseAddress, start != otherStart else { return true }
                return memcmp(start, otherStart, a.count) == 0
            }
        }
        return (result ?? nil) ?? utf8.elementsEqual(other.utf8)
    }
}
