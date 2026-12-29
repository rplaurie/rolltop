import Foundation

/// How a character looks, apart from its line.
struct InlineStyle: Hashable, Sendable {
    private var bits: UInt32 = 0

    static let plain = InlineStyle()

    enum Trait: UInt32, CaseIterable, Sendable {
        case bold = 1, italic = 2, underline = 4, code = 8, strikethrough = 16
    }

    /// Those whose marks must touch text, not spaces. A space at the edge of one is without it.
    static let hugging = [Trait.bold, .italic, .strikethrough]

    init(_ traits: Trait...) {
        for trait in traits { self[trait] = true }
    }

    subscript(trait: Trait) -> Bool {
        get { bits & trait.rawValue != 0 }
        set { if newValue { bits |= trait.rawValue } else { bits &= ~trait.rawValue } }
    }

    /// The link that the character is part of, as an index into the line's links.
    var link: Int? {
        get { bits >> 8 == 0 ? nil : Int(bits >> 8) - 1 }
        set { bits = bits & 0xFF | (newValue.map { UInt32($0 + 1) << 8 } ?? 0) }
    }

    /// Both together. The links of this one come after `count` others.
    fileprivate func adding(_ other: InlineStyle, linksFrom count: Int) -> InlineStyle {
        var style = other
        for trait in Trait.allCases where self[trait] { style[trait] = true }
        if let link { style.link = link + count }
        return style
    }

    /// All but links and code, which don't go on when typing at their edges.
    var typed: InlineStyle {
        var style = self
        style.link = nil
        style[.code] = false
        return style
    }
}

/// The text of one line, as it shows. It is the source without the marks: each of its UTF-16
/// units is one of the source, so places in one are easy to find in the other.
struct LineText {
    struct Link: Equatable {
        /// `[`, or `![` of an image.
        var opening: [unichar]
        /// `](address "title")`.
        var closing: [unichar]
        var destination: String
    }

    /// A pair of marks around a part of the content.
    fileprivate struct Pair {
        var style: InlineStyle
        var opening: Range<Int>
        var content: Range<Int>
        var closing: Range<Int>
    }

    /// The source, without the marks that the line starts with.
    let content: [unichar]
    let units: [unichar]
    /// Where each unit is in the content.
    let places: [Int]
    let styles: [InlineStyle]
    /// Whether a unit has a backslash before it, which doesn't show.
    let isEscaped: [Bool]
    let links: [Link]
    fileprivate let pairs: [Pair]
    /// Whether the line is too long to have marks that are hidden.
    let isLong: Bool

    var count: Int { units.count }

    private init(
        content: [unichar], units: [unichar], places: [Int], styles: [InlineStyle], isEscaped: [Bool], links: [Link], pairs: [Pair],
        isLong: Bool
    ) {
        self.content = content
        self.units = units
        self.places = places
        self.styles = styles
        self.isEscaped = isEscaped
        self.links = links
        self.pairs = pairs
        self.isLong = isLong
    }

    /// Text without any marks: code, or a line that is too long.
    init(literal units: [unichar], isLong: Bool = false) {
        self.init(
            content: units, units: units, places: Array(units.indices), styles: Array(repeating: .plain, count: units.count),
            isEscaped: Array(repeating: false, count: units.count), links: [], pairs: [], isLong: isLong
        )
    }

    init(_ line: MarkdownLine, in text: NSString) {
        let range = line.contentRange
        let content = [unichar](unsafeUninitializedCapacity: range.length) { buffer, count in
            if let start = buffer.baseAddress { text.getCharacters(start, range: range) }
            count = range.length
        }
        guard !line.inlines.isEmpty else {
            self.init(literal: content, isLong: line.range.length > MarkdownParser.longestStyledLine)
            return
        }

        func local(_ range: NSRange) -> Range<Int> {
            range.location - line.contentRange.location..<NSMaxRange(range) - line.contentRange.location
        }
        var pairs: [Pair] = [], links: [Link] = [], escapes: [Int] = []
        for inline in line.inlines {
            switch inline {
            case .emphasis(let emphasis):
                pairs.append(Pair(
                    style: InlineStyle(emphasis.strong ? .bold : .italic),
                    opening: local(emphasis.opening), content: local(emphasis.content), closing: local(emphasis.closing)
                ))
            case .strikethrough(let strikethrough):
                pairs.append(Pair(
                    style: InlineStyle(.strikethrough), opening: local(strikethrough.opening), content: local(strikethrough.content),
                    closing: local(strikethrough.closing)
                ))
            case .underline(let underline):
                pairs.append(Pair(
                    style: InlineStyle(.underline),
                    opening: local(underline.opening), content: local(underline.content), closing: local(underline.closing)
                ))
            case .code(let code):
                pairs.append(Pair(
                    style: InlineStyle(.code), opening: local(code.opening), content: local(code.content), closing: local(code.closing)
                ))
            case .link(let link):
                var style = InlineStyle()
                style.link = links.count
                pairs.append(Pair(style: style, opening: local(link.opening), content: local(link.text), closing: local(link.closing)))
                links.append(Link(
                    opening: Array(content[local(link.opening)]), closing: Array(content[local(link.closing)]), destination: link.destination
                ))
            case .escape(let range):
                escapes.append(local(range).lowerBound)
            }
        }

        // Marks can be nested thousands deep, so this counts what starts and ends at each place,
        // and goes through the line once.
        var changes = [SIMD4<Int32>](repeating: .zero, count: content.count + 1)
        var hidden = [Bool](repeating: false, count: content.count)
        var special = [InlineStyle](repeating: .plain, count: content.count)
        for pair in pairs {
            for place in pair.opening { hidden[place] = true }
            for place in pair.closing { hidden[place] = true }
            // Links and code don't nest in others of their kind.
            if pair.style[.code] { for place in pair.content { special[place][.code] = true } }
            if let link = pair.style.link { for place in pair.content { special[place].link = link } }
            let change = SIMD4<Int32>(
                pair.style[.bold] ? 1 : 0, pair.style[.italic] ? 1 : 0, pair.style[.underline] ? 1 : 0, pair.style[.strikethrough] ? 1 : 0
            )
            changes[pair.content.lowerBound] &+= change
            changes[pair.content.upperBound] &-= change
        }
        for escape in escapes { hidden[escape] = true }

        var units: [unichar] = [], places: [Int] = [], styles: [InlineStyle] = [], isEscaped: [Bool] = []
        units.reserveCapacity(content.count)
        places.reserveCapacity(content.count)
        styles.reserveCapacity(content.count)
        isEscaped.reserveCapacity(content.count)
        var open = SIMD4<Int32>.zero
        var nextEscape = 0
        for place in content.indices {
            open &+= changes[place]
            guard !hidden[place] else { continue }
            var style = special[place]
            if open.x > 0 { style[.bold] = true }
            if open.y > 0 { style[.italic] = true }
            if open.z > 0 { style[.underline] = true }
            if open.w > 0 { style[.strikethrough] = true }
            while nextEscape < escapes.count, escapes[nextEscape] < place - 1 { nextEscape += 1 }
            units.append(content[place])
            places.append(place)
            styles.append(style)
            isEscaped.append(nextEscape < escapes.count && escapes[nextEscape] == place - 1)
        }
        self.init(
            content: content, units: units, places: places, styles: styles, isEscaped: isEscaped, links: links, pairs: pairs, isLong: false
        )
    }

    /// The first unit at or after a place in the content.
    func index(at place: Int) -> Int {
        var low = 0, high = places.count
        while low < high {
            let middle = (low + high) / 2
            if places[middle] < place { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// Goes through the parts that look the same, in order, without making an array of them.
    func forEachRun(_ body: (_ range: Range<Int>, _ style: InlineStyle) -> Void) {
        var start = 0
        while start < count {
            let style = styles[start]
            var end = start + 1
            while end < count, styles[end] == style { end += 1 }
            body(start..<end, style)
            start = end
        }
    }

    /// The word that has letters on both sides of `index`.
    func word(around index: Int) -> Range<Int>? {
        func isWord(_ index: Int) -> Bool {
            let c = units[index]
            // Halves of letters beyond the first 65,536 count too.
            guard let scalar = UnicodeScalar(c) else { return true }
            return CharacterSet.alphanumerics.contains(scalar) || c == Char.singleQuote
        }
        guard index > 0, index < count, isWord(index - 1), isWord(index) else { return nil }
        return range(around: index, where: isWord)
    }

    /// The units around `index` that belong to the same link.
    func linkRange(at index: Int) -> Range<Int>? {
        guard styles.indices.contains(index), let link = styles[index].link else { return nil }
        return range(around: index) { styles[$0].link == link }
    }

    func range(around index: Int, where matches: (Int) -> Bool) -> Range<Int> {
        var start = index, end = index
        while start > 0, matches(start - 1) { start -= 1 }
        while end < count, matches(end) { end += 1 }
        return start..<end
    }
}

// MARK: - Changing a line

/// What a line should show after an edit, before there is a source for it.
struct LineDraft {
    var units: [unichar]
    var styles: [InlineStyle]
    var links: [LineText.Link]
    var isEscaped: [Bool]
    /// The smallest change to the source, which mostly is right.
    var candidate: [unichar]?
    /// The start and the end that the edit doesn't touch: how many units, and their source.
    var head: (count: Int, source: ArraySlice<unichar>) = (0, [])
    var tail: (count: Int, source: ArraySlice<unichar>) = (0, [])
    /// Whether some of it is from a line without hidden marks. Then marks are to appear or
    /// disappear with the length of the line.
    var isLong = false

    /// The text of a line that has this source behind its marks.
    init(source: [unichar]) {
        let text = NSString(units: source)
        self.init(LineText(MarkdownParser.parseLine(text, NSRange(location: 0, length: source.count)), in: text))
    }

    /// `units` as they are, without any style.
    init(literal units: [unichar]) {
        self.units = units
        styles = Array(repeating: .plain, count: units.count)
        links = []
        isEscaped = Array(repeating: false, count: units.count)
        candidate = units
    }

    /// The same as `text`.
    init(_ text: LineText) {
        units = text.units
        styles = text.styles
        links = text.links
        isEscaped = text.isEscaped
        candidate = text.content
        isLong = text.isLong
    }

    static func + (a: LineDraft, b: LineDraft) -> LineDraft {
        var both = a
        both.units += b.units
        both.isEscaped += b.isEscaped
        both.styles += b.styles.map { $0.adding(.plain, linksFrom: a.links.count) }
        both.links += b.links
        both.candidate = a.candidate.flatMap { first in b.candidate.map { first + $0 } }
        both.tail = b.tail
        both.isLong = a.isLong || b.isLong
        return both
    }
}

extension LineText {
    /// Whether nothing is hidden or formatted around the place before the unit at `index`.
    private func isPlainGap(_ index: Int) -> Bool {
        if index > 0, styles[index - 1] != .plain { return false }
        if index < count, styles[index] != .plain { return false }
        return (index < count ? places[index] : content.count) == (index > 0 ? places[index - 1] + 1 : 0)
    }

    /// The part before `index` that has nothing to do with what is after it.
    private func head(before index: Int) -> (count: Int, source: ArraySlice<unichar>) {
        var index = index
        while index > 0, !isPlainGap(index) { index -= 1 }
        return (index, content[..<(index == 0 ? 0 : index < count ? places[index] : content.count)])
    }

    private func tail(after index: Int) -> (count: Int, source: ArraySlice<unichar>) {
        var index = index
        while index < count, !isPlainGap(index) { index += 1 }
        return (count - index, content[(index < count ? places[index] : content.count)...])
    }

    /// The units from `start` to `end` of a pair of marks.
    private func shown(_ pair: Pair) -> Range<Int> {
        let start = index(at: pair.content.lowerBound)
        return start..<max(start, index(at: pair.content.upperBound))
    }

    /// Only the units in `range`, with the marks that still have some of them.
    func slice(_ range: Range<Int>) -> LineDraft {
        var draft = LineDraft(literal: Array(units[range]))
        draft.styles = Array(styles[range])
        draft.isEscaped = Array(isEscaped[range])
        draft.links = links
        draft.isLong = isLong
        draft.candidate = pairs.isEmpty && !isEscaped.contains(true) ? draft.units : source(
            isKept: { range.contains($0) },
            keepsPair: { pair in
                let shown = shown(pair)
                return max(shown.lowerBound, range.lowerBound) < min(shown.upperBound, range.upperBound)
            }
        )
        if range.upperBound < count, range.lowerBound == 0 { draft.head = head(before: range.upperBound) }
        if range.lowerBound > 0, range.upperBound == count { draft.tail = tail(after: range.lowerBound) }
        return draft
    }

    /// With `text` in place of the units in `range`, in `style` besides its own.
    func replacing(_ range: Range<Int>, with text: LineDraft, style: InlineStyle) -> LineDraft {
        let inserted = text.candidate ?? text.units
        var draft = LineDraft(self)
        draft.units.replaceSubrange(range, with: text.units)
        draft.styles.replaceSubrange(range, with: text.styles.map { $0.adding(style, linksFrom: links.count) })
        draft.isEscaped.replaceSubrange(range, with: text.isEscaped)
        draft.links += text.links
        draft.head = head(before: range.lowerBound)
        draft.tail = tail(after: range.upperBound)
        if pairs.isEmpty, !isEscaped.contains(true) {
            draft.candidate = style == .plain ? Array(units[..<range.lowerBound]) + inserted + Array(units[range.upperBound...]) : nil
            return draft
        }

        func remains(_ pair: Pair) -> Bool {
            let shown = shown(pair)
            return shown.lowerBound < range.lowerBound && !shown.isEmpty || shown.upperBound > range.upperBound && !shown.isEmpty
        }
        if inserted.isEmpty {
            draft.candidate = source(isKept: { !range.contains($0) }, keepsPair: remains)
        } else if let gap = gap(replacing: range, style: style) {
            draft.candidate = source(
                isKept: { !range.contains($0) },
                keepsPair: { remains($0) || $0.content.lowerBound <= gap && gap <= $0.content.upperBound },
                inserted: inserted, at: gap
            )
        } else {
            draft.candidate = nil
        }
        return draft
    }

    /// The same text with other styles.
    func restyled(_ range: Range<Int>, _ change: (Int, inout InlineStyle) -> Void) -> LineDraft {
        var draft = LineDraft(self)
        for index in range { change(index, &draft.styles[index]) }
        draft.candidate = nil
        draft.head = head(before: range.lowerBound)
        draft.tail = tail(after: range.upperBound)
        return draft
    }

    private func source(
        isKept: (Int) -> Bool, keepsPair: (Pair) -> Bool, inserted: [unichar] = [], at gap: Int = 0
    ) -> [unichar] {
        var keeps = [Bool](repeating: false, count: content.count)
        for index in units.indices where isKept(index) {
            keeps[places[index]] = true
            if isEscaped[index] { keeps[places[index] - 1] = true }
        }
        for pair in pairs where keepsPair(pair) {
            for place in pair.opening { keeps[place] = true }
            for place in pair.closing { keeps[place] = true }
        }
        var source: [unichar] = []
        source.reserveCapacity(content.count + inserted.count)
        for place in 0...content.count {
            if place == gap { source += inserted }
            if place < content.count, keeps[place] { source.append(content[place]) }
        }
        return source
    }

    /// A place in the content between the units around `range` where text has this style.
    private func gap(replacing range: Range<Int>, style: InlineStyle) -> Int? {
        let start = range.lowerBound > 0 ? places[range.lowerBound - 1] + 1 : 0
        let end = range.upperBound < count ? places[range.upperBound] - (isEscaped[range.upperBound] ? 1 : 0) : content.count
        guard start <= end else { return nil }
        var changes = [SIMD8<Int32>](repeating: .zero, count: end - start + 2)
        var isInMark = [Bool](repeating: false, count: end - start + 1)
        var links = [Int?](repeating: nil, count: end - start + 1)
        for pair in pairs where pair.opening.lowerBound <= end && pair.closing.upperBound >= start {
            for mark in [pair.opening, pair.closing] {
                for place in max(mark.lowerBound + 1, start)..<max(min(mark.upperBound, end + 1), max(mark.lowerBound + 1, start)) {
                    isInMark[place - start] = true
                }
            }
            let from = max(pair.content.lowerBound, start), to = min(pair.content.upperBound, end)
            guard from <= to else { continue }
            var change = SIMD8<Int32>.zero
            for (index, trait) in InlineStyle.Trait.allCases.enumerated() where pair.style[trait] { change[index] = 1 }
            changes[from - start] &+= change
            changes[to + 1 - start] &-= change
            if let link = pair.style.link { for place in from...to { links[place - start] = link } }
        }
        var open = SIMD8<Int32>.zero
        for place in start...end {
            open &+= changes[place - start]
            guard !isInMark[place - start] else { continue }
            var found = InlineStyle()
            for (index, trait) in InlineStyle.Trait.allCases.enumerated() where open[index] > 0 { found[trait] = true }
            found.link = links[place - start]
            if found == style { return place }
        }
        return nil
    }
}

// MARK: - Completing marks

extension LineText {
    /// The line as it is once the marks that end before the unit at `end` are marks, and not text.
    /// Nil if there is nothing for them to complete, or if anything else would change.
    func completingMarks(at end: Int, after prefix: [unichar]) -> (text: LineText, caret: Int, typed: InlineStyle)? {
        let mark = units[end - 1]
        // The units that could have been escaped, because they were to be text until now.
        var start = end - 1
        var marks = 1
        switch mark {
        case Char.asterisk, Char.underscore, Char.tilde, Char.backtick:
            while start > 0, units[start - 1] == mark { start -= 1 }
            marks = end - start
            guard mark == Char.backtick else { break }
            // What is in the code hasn't been code until now.
            var run = 0, index = start
            while index > 0 {
                index -= 1
                run = units[index] == mark ? run + 1 : 0
                if run == marks, index == 0 || units[index - 1] != mark { break }
            }
            guard run == marks else { return nil }
            start = index
        case Char.closeParen:
            guard let address = (1..<end).last(where: { units[$0] == Char.openParen && units[$0 - 1] == Char.closeBracket }) else { return nil }
            start = address - 1
        case Char.greaterThan:
            guard end >= 4, let tag = UnderlineTag.tag(at: end - 4, characterAt: { $0 < end ? units[$0] : nil }), tag.isClosing else { return nil }
            start = end - 4
        default:
            return nil
        }

        var trial: [unichar] = []
        /// Where the units are in it.
        var newPlaces: [Int] = []
        var place = 0
        // `***` at the start got a backslash so as not to be a rule.
        let isRule = units.count > 3 && units[..<3].allSatisfy { $0 == mark }
        for index in units.indices {
            let unescapes = isEscaped[index] && (index >= start && index < end || index == 0 && isRule)
            trial += content[place..<places[index] - (unescapes ? 1 : 0)]
            newPlaces.append(trial.count)
            trial.append(units[index])
            place = places[index] + 1
        }
        trial += content[place...]
        guard let parsed = LineDraft.parse(trial, after: prefix), parsed.isBlockRight else { return nil }
        let text = parsed.text
        let endPlace = newPlaces[end - 1] + 1
        guard let pair = text.pairs.first(where: { $0.closing.upperBound == endPlace }) else { return nil }

        // Which units have become marks.
        var hidden: [Int] = []
        var next = 0
        for index in units.indices {
            guard next < text.count, text.places[next] == newPlaces[index] else {
                hidden.append(index)
                continue
            }
            let isInside = pair.content.contains(newPlaces[index])
            for trait in InlineStyle.Trait.allCases where styles[index][trait] != text.styles[next][trait] {
                guard isInside, text.styles[next][trait] || Char.isWhitespace(units[index]) else { return nil }
            }
            if !isInside, (styles[index].link == nil) != (text.styles[next].link == nil) { return nil }
            next += 1
        }
        // Otherwise something shows that didn't before.
        guard next == text.count else { return nil }
        if mark == Char.asterisk || mark == Char.underscore || mark == Char.tilde {
            // The first `*` at the end of `**bold*` isn't for italics. One more is about to come.
            guard hidden.count == 2 * marks, hidden.suffix(marks).first == start, let first = hidden.first,
                  hidden.prefix(marks).elementsEqual(first..<first + marks), units[first..<first + marks].allSatisfy({ $0 == mark }),
                  first == 0 || units[first - 1] != mark
            else { return nil }
        } else {
            guard hidden.allSatisfy({ pair.opening.contains(newPlaces[$0]) || pair.closing.contains(newPlaces[$0]) }) else { return nil }
        }
        var typed = InlineStyle()
        for pair in text.pairs where pair.content.lowerBound <= endPlace && endPlace <= pair.content.upperBound {
            for trait in InlineStyle.Trait.allCases where pair.style[trait] { typed[trait] = true }
        }
        return (text, text.index(at: endPlace), typed.typed)
    }
}

// MARK: - Finding the source

extension LineDraft {
    /// The line that shows exactly these units, in the source behind `prefix`. The styles are
    /// the same too if Markdown has a way to write them: `a**"b"**c` isn't bold, for example.
    func resolved(after prefix: [unichar]) -> LineText {
        if isLong {
            return Self.parse(candidate ?? units, after: prefix)?.text ?? LineText(literal: candidate ?? units, isLong: true)
        }
        var best: (text: LineText, misses: Int)?
        /// Returns whether `content` is just right.
        func check(_ content: [unichar]) -> Bool {
            guard let text = shown(by: content, after: prefix) else { return false }
            let misses = misses(in: text)
            if misses < best?.misses ?? .max { best = (text, misses) }
            return misses == 0
        }
        if let candidate, check(candidate) { return best!.text }

        let middle = head.count..<max(head.count, units.count - tail.count)
        // A character that would complete some marks. With only that one escaped, they are ready
        // for `completingMarks`.
        if middle.count == 1, Char.isASCIIPunctuation(units[middle.lowerBound]), !styles[middle.lowerBound][.code],
           check(head.source + [Char.backslash, units[middle.lowerBound]] + tail.source) { return best!.text }
        for range in [middle, units.indices] {
            // The start and the end as they were, and then all of it anew.
            let isWhole = range == units.indices
            for way in MarkdownWriter.Way.all {
                let written = MarkdownWriter(self, way).write(range)
                if check(isWhole ? written : head.source + written + tail.source) { return best!.text }
            }
            if middle == units.indices { break }
        }
        // Some of the bold or italic can't be written, so do without. The text itself matters more.
        for traits in [
            [InlineStyle.Trait.italic], [.bold], [.strikethrough], [.bold, .italic], [.bold, .strikethrough], [.italic, .strikethrough],
            InlineStyle.hugging,
        ] {
            var other = self
            for index in units.indices { for trait in traits { other.styles[index][trait] = false } }
            for way in MarkdownWriter.Way.all where way.escapes { _ = check(MarkdownWriter(other, way).write(units.indices)) }
        }
        if let best { return best.text }
        var plain = self
        plain.styles = Array(repeating: .plain, count: units.count)
        let written = MarkdownWriter(plain, .escaped).write(units.indices)
        return shown(by: written, after: prefix) ?? Self.parse(written, after: prefix)?.text ?? LineText(literal: written)
    }

    /// The line for `content` if it has exactly these units, with a backslash at the start if it
    /// would be a list item, for example, without that.
    private func shown(by content: [unichar], after prefix: [unichar]) -> LineText? {
        guard var parsed = Self.parse(content, after: prefix) else { return nil }
        if !parsed.isBlockRight {
            guard let escaped = Self.escapingStart(of: content), let again = Self.parse(escaped, after: prefix), again.isBlockRight else {
                return nil
            }
            parsed = again
        }
        // A line that has become too long shows its marks.
        return parsed.text.isLong || parsed.text.units == units ? parsed.text : nil
    }

    fileprivate static func parse(_ content: [unichar], after prefix: [unichar]) -> (text: LineText, isBlockRight: Bool)? {
        let all = prefix + content
        let source = NSString(characters: all, length: all.count)
        let line = MarkdownParser.parseLine(source, NSRange(location: 0, length: all.count))
        // Only a quote can have code in it.
        let isFence = line.block == .paragraph && MarkdownParser.fence(content) != nil
        guard line.contentRange.location == prefix.count, !isFence else {
            return (LineText(literal: content), false)
        }
        return (LineText(line, in: source), true)
    }

    /// `content` with a backslash before the first mark, as in `\- a` and `1\. b`.
    private static func escapingStart(of content: [unichar]) -> [unichar]? {
        guard var place = content.firstIndex(where: { !Char.isSpaceOrTab($0) }) else { return nil }
        while place < content.count, Char.isDigit(content[place]) { place += 1 }
        guard place < content.count, Char.isASCIIPunctuation(content[place]) else { return nil }
        var escaped = content
        escaped.insert(Char.backslash, at: place)
        return escaped
    }

    /// How many units don't have the style that they should. Nobody sees whether a space is bold.
    private func misses(in text: LineText) -> Int {
        guard !text.isLong else { return 0 }
        var misses = 0
        var links: [Int: Int] = [:]
        for index in units.indices {
            var wanted = styles[index], found = text.styles[index]
            if Char.isWhitespace(units[index]) {
                for trait in InlineStyle.hugging {
                    wanted[trait] = false
                    found[trait] = false
                }
            }
            if let link = wanted.link, let other = found.link {
                if links[link] == nil, self.links[link].destination == text.links[other].destination { links[link] = other }
                if links[link] == other { found.link = link }
            }
            if wanted != found { misses += 1 }
        }
        return misses
    }
}

/// Writes a part of a line as Markdown from the styles of its units.
private struct MarkdownWriter {
    struct Way {
        /// Whether to escape everything that can be a mark, not only what was escaped before.
        var escapes: Bool
        /// `_` works where the `*` of another mark is next to it, but not inside a word.
        var italic: unichar
        /// Whether bold, italic and strikethrough always go inside of links and `<u>`. In `**[a](b)**c`, they
        /// couldn't end, because there is punctuation before them and a letter after them.
        var isInside: Bool

        static let escaped = Way(escapes: true, italic: Char.asterisk, isInside: true)
        static let all = [false, true].flatMap { escapes in
            [false, true].flatMap { isInside in
                [Char.asterisk, Char.underscore].map { Way(escapes: escapes, italic: $0, isInside: isInside) }
            }
        }
    }

    /// From the outermost to the innermost, for those that end at the same place.
    private enum Mark: Int, CaseIterable {
        case underline, link, strikethrough, bold, italic, code

        var isHugging: Bool { self == .strikethrough || self == .bold || self == .italic }
    }

    private struct Open {
        var mark: Mark
        var end: Int
        var closing: [unichar]
    }

    private let draft: LineDraft
    private let way: Way
    private var styles: [InlineStyle]

    init(_ draft: LineDraft, _ way: Way) {
        self.draft = draft
        self.way = way
        styles = draft.styles
        prepare()
    }

    private var units: [unichar] { draft.units }

    /// Makes the styles such that Markdown can say them, where it doesn't change how they look.
    private mutating func prepare() {
        // One piece of code looks the same all through.
        for index in units.indices.dropFirst() where styles[index][.code] && styles[index - 1][.code] && styles[index].link == styles[index - 1].link {
            styles[index] = styles[index - 1]
        }
        for trait in InlineStyle.hugging {
            // The marks must touch text, not spaces. Between two bold words, the space is bold too.
            var last: Int?
            for index in units.indices where !Char.isWhitespace(units[index]) || styles[index][.code] {
                let isOn = last.map { styles[$0][trait] } == true && styles[index][trait]
                for space in (last.map { $0 + 1 } ?? 0)..<index { styles[space][trait] = isOn }
                last = index
            }
            for space in (last.map { $0 + 1 } ?? 0)..<units.count { styles[space][trait] = false }
            // Between a letter and `**`, punctuation has to stay outside.
            for index in units.indices where styles[index][trait] && !styles[index][.code] && Char.isPunctuation(units[index]) {
                let isStart = index > 0 && !styles[index - 1][trait] && isLetter(index - 1)
                let isEnd = index + 1 < units.count && !styles[index + 1][trait] && isLetter(index + 1)
                if isStart || isEnd { styles[index][trait] = false }
            }
        }
    }

    private func isLetter(_ index: Int) -> Bool { !Char.isWhitespace(units[index]) && !Char.isPunctuation(units[index]) }

    private func has(_ mark: Mark, _ index: Int) -> Bool {
        switch mark {
        case .underline: styles[index][.underline]
        case .link: styles[index].link != nil
        case .strikethrough: styles[index][.strikethrough]
        case .bold: styles[index][.bold]
        case .italic: styles[index][.italic]
        case .code: styles[index][.code]
        }
    }

    /// Whether the mark goes on from the unit before `index`.
    private func goesOn(_ mark: Mark, _ index: Int) -> Bool {
        guard has(mark, index) else { return false }
        return mark == .link || mark == .code ? styles[index].link == styles[index - 1].link && has(mark, index - 1) : has(mark, index - 1)
    }

    func write(_ range: Range<Int>) -> [unichar] {
        // Where each mark that is on at a unit ends.
        var ends = Mark.allCases.map { _ in [Int](repeating: 0, count: range.count) }
        for mark in Mark.allCases {
            for index in range.reversed() where has(mark, index) {
                let next = index + 1
                ends[mark.rawValue][index - range.lowerBound] =
                    next < range.upperBound && goesOn(mark, next) ? ends[mark.rawValue][next - range.lowerBound] : next
            }
        }

        var output: [unichar] = []
        var open: [Open] = []
        func close(from index: Int) {
            for mark in open[index...].reversed() { output += mark.closing }
            open.removeSubrange(index...)
        }
        for index in range {
            func end(_ mark: Mark) -> Int { ends[mark.rawValue][index - range.lowerBound] }
            var starting = Mark.allCases.filter { has($0, index) && (index == range.lowerBound || !goesOn($0, index)) }
            if let first = open.firstIndex(where: { $0.end <= index }) { close(from: first) }
            // Links and code are never cut in two, so what ends inside of them starts there again.
            for mark in starting where mark == .link || mark == .code || mark == .underline && way.isInside {
                let cuts = way.isInside && mark != .code
                if let first = open.firstIndex(where: { $0.end < end(mark) || cuts && $0.mark.isHugging }) {
                    close(from: first)
                }
            }
            starting = Mark.allCases.filter { mark in has(mark, index) && !open.contains { $0.mark == mark } }
            starting.sort { a, b in
                if way.isInside, a.isHugging != b.isHugging { return b.isHugging || a == .code }
                return end(a) == end(b) ? a.rawValue < b.rawValue : end(a) > end(b)
            }
            for mark in starting {
                let marks = marks(mark, index..<end(mark))
                output += marks.opening
                open.append(Open(mark: mark, end: end(mark), closing: marks.closing))
            }
            if needsEscape(index) { output.append(Char.backslash) }
            output.append(units[index])
        }
        close(from: 0)
        return output
    }

    private func marks(_ mark: Mark, _ range: Range<Int>) -> (opening: [unichar], closing: [unichar]) {
        switch mark {
        case .underline: return (Array(UnderlineTag.opening.utf16), Array(UnderlineTag.closing.utf16))
        case .strikethrough: return ([Char.tilde, Char.tilde], [Char.tilde, Char.tilde])
        case .bold: return ([Char.asterisk, Char.asterisk], [Char.asterisk, Char.asterisk])
        case .italic: return ([way.italic], [way.italic])
        case .link:
            let link = draft.links[styles[range.lowerBound].link!]
            return (link.opening, link.closing)
        case .code:
            // As many backticks as aren't in the code.
            var runs = Set<Int>(), run = 0
            for index in range {
                if units[index] == Char.backtick { run += 1 } else if run > 0 { runs.insert(run); run = 0 }
            }
            runs.insert(run)
            var marks = [Char.backtick]
            while runs.contains(marks.count) { marks.append(Char.backtick) }
            let first = units[range.lowerBound], last = units[range.upperBound - 1]
            let needsSpace = first == Char.backtick || last == Char.backtick
                || first == Char.space && last == Char.space && units[range].contains { $0 != Char.space }
            return needsSpace ? (marks + [Char.space], [Char.space] + marks) : (marks, marks)
        }
    }

    private func needsEscape(_ index: Int) -> Bool {
        if styles[index][.code] { return false }
        if draft.isEscaped[index] { return true }
        guard way.escapes else { return false }
        switch units[index] {
        case Char.backslash, Char.asterisk, Char.underscore, Char.backtick, Char.openBracket, Char.closeBracket, Char.exclamation: return true
        case Char.tilde:
            return [index - 1, index, index + 1].contains {
                units.indices.contains($0) && ($0 != index && units[$0] == Char.tilde || styles[$0][.strikethrough])
            }
        case Char.lessThan: return UnderlineTag.tag(at: index) { units.indices.contains($0) ? units[$0] : nil } != nil
        default: return false
        }
    }
}
