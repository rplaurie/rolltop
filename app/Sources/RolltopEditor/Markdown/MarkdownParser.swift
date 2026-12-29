import Foundation

/// Parses Rolltop's Markdown subset into lines with block and inline structure. Looks at one
/// line at a time: `MarkdownDocument` finds fenced blocks of code and underlined headings.
///
/// Emphasis and `~~` follow the CommonMark delimiter rules (flanking, the rule of
/// three, `_` not matching inside words), but only within one line. As in
/// CommonMark, `<u>` and `</u>` are ordinary punctuation to those rules.
public enum MarkdownParser {
    /// The longest line that has inline styles, in UTF-16 units. In a longer one, links and
    /// marks such as `**` are plain text, and `LongLineContentStorage` lays it out in pieces.
    static let longestStyledLine = 8000

    /// Parses every line of `text`.
    public static func parse(_ text: String) -> [MarkdownLine] {
        let string = text as NSString
        return parse(string, in: NSRange(location: 0, length: string.length))
    }

    /// Parses every whole line that `range` touches. Lines longer than `limit` get no inlines.
    static func parse(_ text: NSString, in range: NSRange, limit: Int = longestStyledLine) -> [MarkdownLine] {
        let paragraphs = text.paragraphRange(for: range)
        let end = NSMaxRange(paragraphs)
        var lines: [MarkdownLine] = []
        var location = paragraphs.location
        repeat {
            let line = lineRange(in: text, at: location)
            lines.append(parseLine(text, line.contents, limit: limit))
            location = line.end
        } while location < end
        return lines
    }

    /// Parses the line containing `location`.
    public static func line(in text: NSString, at location: Int) -> MarkdownLine {
        line(in: text, at: location, limit: longestStyledLine)
    }

    static func line(in text: NSString, at location: Int, limit: Int) -> MarkdownLine {
        parseLine(text, lineRange(in: text, at: location).contents, limit: limit)
    }

    /// The line containing `location`: its contents without the line break,
    /// and where the next line starts.
    static func lineRange(in text: NSString, at location: Int) -> (contents: NSRange, end: Int) {
        var start = 0
        var end = 0
        var contentsEnd = 0
        text.getParagraphStart(&start, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: location, length: 0))
        return (NSRange(location: start, length: contentsEnd - start), end)
    }

    static func parseLine(_ text: NSString, _ range: NSRange, limit: Int = longestStyledLine) -> MarkdownLine {
        let (quote, quoteDepth) = parseQuote(text, range)
        let rest = NSRange(location: NSMaxRange(quote), length: NSMaxRange(range) - NSMaxRange(quote))
        var line = MarkdownLine(range: range, quote: quote, quoteDepth: quoteDepth, block: .paragraph, inlines: [])
        if let heading = parseHeading(text, rest) {
            line.block = .heading(heading)
        } else if isRule(text, rest) {
            line.block = .rule
        } else if let item = parseListItem(text, rest) {
            line.block = .listItem(item)
        }
        guard range.length <= limit else { return line }
        var inlineParser = InlineParser(text: text, range: line.contentRange)
        line.inlines = inlineParser.parse()
        return line
    }

    // MARK: - Blocks

    // Exactly one space or tab after a mark belongs to it. More of them are text, or a space
    // that is typed at the start of an item would be nowhere to be seen.

    /// The space after `>` can be missing. What the user types never lacks it: without one, it's
    /// stored as text.
    private static func parseQuote(_ text: NSString, _ range: NSRange) -> (range: NSRange, depth: Int) {
        let quote = quote(length: range.length) { text.character(at: range.location + $0) }
        return (NSRange(location: range.location, length: quote.length), quote.depth)
    }

    /// The marks of a quote at the start of a line, and how many levels they are. In code, what
    /// comes after the levels of the block is text, so there is a `limit`.
    @inline(__always)
    static func quote(length: Int, limit: Int = .max, _ character: (Int) -> unichar) -> (length: Int, depth: Int) {
        var index = 0, depth = 0
        while index < length, depth < limit, character(index) == Char.greaterThan {
            index += 1
            depth += 1
            if index < length, Char.isSpaceOrTab(character(index)) { index += 1 }
        }
        return (index, depth)
    }

    private static func parseHeading(_ text: NSString, _ range: NSRange) -> MarkdownHeading? {
        let end = NSMaxRange(range)
        var index = range.location
        while index < end, index - range.location < 7, text.character(at: index) == Char.hash { index += 1 }
        let level = index - range.location
        guard (1...6).contains(level), index < end, Char.isSpaceOrTab(text.character(at: index)) else { return nil }
        index += 1
        return MarkdownHeading(
            level: level,
            marker: NSRange(location: range.location, length: index - range.location),
            content: NSRange(location: index, length: end - index)
        )
    }

    /// Three or more of the same mark, and nothing else but spaces.
    private static func isRule(_ text: NSString, _ range: NSRange) -> Bool {
        var mark: unichar?, count = 0
        for index in range.location..<NSMaxRange(range) {
            let c = text.character(at: index)
            if Char.isSpaceOrTab(c) { continue }
            guard c == mark || mark == nil && (c == Char.hyphen || c == Char.asterisk || c == Char.underscore) else { return false }
            mark = c
            count += 1
        }
        return count >= 3
    }

    private static func parseListItem(_ text: NSString, _ range: NSRange) -> MarkdownListItem? {
        let end = NSMaxRange(range)
        var index = range.location
        while index < end, Char.isSpaceOrTab(text.character(at: index)) { index += 1 }
        let markerStart = index
        guard index < end else { return nil }

        let kind: MarkdownListItem.Kind
        let first = text.character(at: index)
        if first == Char.hyphen || first == Char.asterisk || first == Char.plus {
            kind = .bullet(Character(UnicodeScalar(first)!))
            index += 1
        } else {
            while index < end, index - markerStart < 9, Char.isDigit(text.character(at: index)) { index += 1 }
            let digits = index - markerStart
            guard digits > 0, index < end else { return nil }
            let delimiter = text.character(at: index)
            guard delimiter == Char.period || delimiter == Char.closeParen else { return nil }
            let number = Int(text.substring(with: NSRange(location: markerStart, length: digits))) ?? 0
            kind = .ordered(number: number, delimiter: Character(UnicodeScalar(delimiter)!))
            index += 1
        }
        let markerEnd = index
        guard index < end, Char.isSpaceOrTab(text.character(at: index)) else { return nil }
        index += 1

        return MarkdownListItem(
            kind: kind,
            indent: NSRange(location: range.location, length: markerStart - range.location),
            marker: NSRange(location: markerStart, length: markerEnd - markerStart),
            prefix: NSRange(location: range.location, length: index - range.location),
            content: NSRange(location: index, length: end - index)
        )
    }

    /// The marks that start or end a block of code: at least three backticks or tildes.
    struct Fence: Equatable {
        var character: unichar
        var count: Int
        /// Whether something follows them, such as the name of a language. Then they can't end a block.
        var hasInfo: Bool

        func closes(_ opening: Fence) -> Bool { character == opening.character && count >= opening.count && !hasInfo }
    }

    /// `characters` gives the units of the line.
    static func fence(length: Int, _ character: (Int) -> unichar) -> Fence? {
        var start = 0
        while start < length, Char.isSpaceOrTab(character(start)) { start += 1 }
        guard length - start >= 3 else { return nil }
        let mark = character(start)
        guard mark == Char.backtick || mark == Char.tilde else { return nil }
        var index = start
        while index < length, character(index) == mark { index += 1 }
        let count = index - start
        guard count >= 3 else { return nil }
        var hasInfo = false
        while index < length {
            let c = character(index)
            // Otherwise it's `code` in a line of text.
            if mark == Char.backtick, c == Char.backtick { return nil }
            if !Char.isSpaceOrTab(c) { hasInfo = true }
            index += 1
        }
        return Fence(character: mark, count: count, hasInfo: hasInfo)
    }

    /// The level of the heading that a line makes of the text above it: 1 for `===` and 2 for
    /// `---`, or else 0. `character` gives the units of the line behind any quote marks.
    ///
    /// CommonMark also takes one or two of them. Here those are text: people write `-- ` above
    /// their name, and a lone `-` is a list that has just begun.
    static func underlineLevel(length: Int, _ character: (Int) -> unichar) -> Int {
        guard length <= longestStyledLine else { return 0 }
        var start = 0
        while start < length, start < 4, character(start) == Char.space { start += 1 }
        guard start < 4, length - start >= 3 else { return 0 }
        let mark = character(start)
        guard mark == Char.equals || mark == Char.hyphen else { return 0 }
        var index = start
        while index < length, character(index) == mark { index += 1 }
        guard index - start >= 3 else { return 0 }
        while index < length, Char.isSpaceOrTab(character(index)) { index += 1 }
        return index < length ? 0 : mark == Char.equals ? 1 : 2
    }

    /// Whether `===` or `---` in the next line, behind as many quote marks, makes a heading of
    /// this one. Only of this one: in Rolltop, each line is a paragraph of its own.
    static func canBeUnderlined(_ text: NSString, _ range: NSRange) -> Bool {
        guard range.length <= longestStyledLine else { return false }
        let line = parseLine(text, range, limit: -1), content = line.contentRange
        guard line.block == .paragraph else { return false }
        func character(_ index: Int) -> unichar { text.character(at: content.location + index) }
        var start = 0
        while start < content.length, Char.isWhitespace(character(start)) {
            // Text that is this far in is code to other apps.
            guard start < 3, character(start) == Char.space else { return false }
            start += 1
        }
        return start < content.length && fence(length: content.length, character) == nil
            && underlineLevel(length: content.length, character) == 0
    }
}

// MARK: - Inlines

/// Takes time in proportion to the length of the line, whatever is in it. Text can come from
/// other people, so nothing here may go through the rest of the line again for each mark.
private struct InlineParser {
    let range: NSRange
    /// The line's own copy, because asking an `NSString` for each character is slow.
    private let characters: [unichar]

    private struct Delimiter {
        var character: unichar
        var start: Int
        var count: Int
        let originalCount: Int
        let canOpen: Bool
        let canClose: Bool
        /// The delimiter before this one that could still open emphasis, or -1.
        var previous: Int

        /// Whether this can pair with `closer`, by CommonMark's rule of three too.
        func opens(_ closer: Delimiter) -> Bool {
            guard character == closer.character, canOpen else { return false }
            return !(canClose || closer.canOpen) || (originalCount + closer.originalCount) % 3 != 0
                || (originalCount % 3 == 0 && closer.originalCount % 3 == 0)
        }
    }

    private struct Bracket {
        var position: Int
        /// Whether a `!` before it makes it an image.
        var isImage: Bool
        /// The number of delimiters before this bracket.
        var delimiterBottom: Int
        /// The number of underline tags before this bracket.
        var tagBottom: Int
    }

    /// The parentheses that can be open at once in a destination, as many as in cmark.
    private static let maximumParenthesisDepth = 32

    private var delimiters: [Delimiter] = []
    private var tags: [(range: NSRange, isClosing: Bool)] = []
    private var brackets: [Bracket] = []
    private var inlines: [MarkdownInline] = []
    /// Where runs of backticks start, for each length. Made for the first backtick.
    private var backticks: [Int: [Int]]?
    /// How many of each length are behind the place where the parser is.
    private var usedBackticks: [Int: Int] = [:]

    init(text: NSString, range: NSRange) {
        self.range = range
        characters = [unichar](unsafeUninitializedCapacity: range.length) { buffer, count in
            if let start = buffer.baseAddress { text.getCharacters(start, range: range) }
            count = range.length
        }
    }

    private var end: Int { NSMaxRange(range) }

    private func char(_ index: Int) -> unichar? {
        index >= range.location && index < end ? characters[index - range.location] : nil
    }

    mutating func parse() -> [MarkdownInline] {
        var index = range.location
        var hasImageMark = false
        while let c = char(index) {
            defer { hasImageMark = c == Char.exclamation }
            switch c {
            case Char.backslash:
                if let next = char(index + 1), Char.isASCIIPunctuation(next) {
                    inlines.append(.escape(NSRange(location: index, length: 1)))
                    index += 2
                } else {
                    index += 1
                }
            case Char.asterisk, Char.underscore, Char.tilde:
                index = scanDelimiterRun(at: index, character: c)
            case Char.backtick:
                index = scanCode(at: index)
            case Char.openBracket:
                brackets.append(Bracket(
                    position: index, isImage: hasImageMark, delimiterBottom: delimiters.count, tagBottom: tags.count
                ))
                index += 1
            case Char.closeBracket:
                index = closeBracket(at: index)
            case Char.lessThan:
                if let tag = UnderlineTag.tag(at: index, characterAt: char) {
                    tags.append(tag)
                    index = NSMaxRange(tag.range)
                } else {
                    index += 1
                }
            default:
                index += 1
            }
        }
        processEmphasis(bottom: 0)
        processUnderlines(bottom: 0)
        return inlines.sorted { a, b in
            let ra = a.sortRange, rb = b.sortRange
            return ra.location != rb.location ? ra.location < rb.location : ra.length > rb.length
        }
    }

    private mutating func scanDelimiterRun(at start: Int, character: unichar) -> Int {
        var index = start
        while char(index) == character { index += 1 }
        // One `~` means "about", and three can start code.
        if character == Char.tilde, index - start != 2 { return index }
        let before = char(start - 1)
        let after = char(index)
        let beforeIsSpace = before.map(Char.isWhitespace) ?? true
        let afterIsSpace = after.map(Char.isWhitespace) ?? true
        let beforeIsPunct = before.map(Char.isPunctuation) ?? false
        let afterIsPunct = after.map(Char.isPunctuation) ?? false
        let leftFlanking = !afterIsSpace && (!afterIsPunct || beforeIsSpace || beforeIsPunct)
        let rightFlanking = !beforeIsSpace && (!beforeIsPunct || afterIsSpace || afterIsPunct)

        let canOpen: Bool
        let canClose: Bool
        if character != Char.underscore {
            canOpen = leftFlanking
            canClose = rightFlanking
        } else {
            canOpen = leftFlanking && (!rightFlanking || beforeIsPunct)
            canClose = rightFlanking && (!leftFlanking || afterIsPunct)
        }
        let count = index - start
        delimiters.append(Delimiter(
            character: character, start: start, count: count, originalCount: count,
            canOpen: canOpen, canClose: canClose, previous: delimiters.count - 1
        ))
        return index
    }

    /// Code goes up to the next run of as many backticks. Without one, the backticks are text.
    private mutating func scanCode(at start: Int) -> Int {
        var contentStart = start
        while char(contentStart) == Char.backtick { contentStart += 1 }
        let count = contentStart - start
        guard let closing = nextBackticks(count, from: contentStart) else { return contentStart }
        var content = contentStart..<closing
        // A space on both sides sets off backticks in the code.
        if content.count > 2, char(content.lowerBound) == Char.space, char(content.upperBound - 1) == Char.space,
           content.contains(where: { char($0) != Char.space }) {
            content = content.lowerBound + 1..<content.upperBound - 1
        }
        inlines.append(.code(MarkdownCode(
            opening: NSRange(location: start, length: content.lowerBound - start),
            content: NSRange(content),
            closing: NSRange(location: content.upperBound, length: closing + count - content.upperBound)
        )))
        return closing + count
    }

    private mutating func nextBackticks(_ count: Int, from start: Int) -> Int? {
        if backticks == nil {
            var found: [Int: [Int]] = [:]
            var index = start
            while let c = char(index) {
                guard c == Char.backtick else {
                    index += 1
                    continue
                }
                let run = index
                while char(index) == Char.backtick { index += 1 }
                found[index - run, default: []].append(run)
            }
            backticks = found
        }
        guard let runs = backticks?[count] else { return nil }
        // The parser only goes forward, so each run is passed once.
        var used = usedBackticks[count] ?? 0
        while used < runs.count, runs[used] < start { used += 1 }
        usedBackticks[count] = used
        return used < runs.count ? runs[used] : nil
    }

    private mutating func closeBracket(at index: Int) -> Int {
        guard let opener = brackets.popLast() else { return index + 1 }
        guard char(index + 1) == Char.openParen, index > opener.position + 1,
              let tail = parseLinkTail(from: index + 2)
        else { return index + 1 }

        processEmphasis(bottom: opener.delimiterBottom)
        delimiters.removeSubrange(opener.delimiterBottom...)
        processUnderlines(bottom: opener.tagBottom)
        tags.removeSubrange(opener.tagBottom...)
        // Links don't nest: earlier `[` can no longer start a link.
        brackets.removeAll(keepingCapacity: true)

        let opening = opener.isImage ? opener.position - 1 : opener.position
        inlines.append(.link(MarkdownLink(
            opening: NSRange(location: opening, length: opener.position + 1 - opening),
            text: NSRange(location: opener.position + 1, length: index - opener.position - 1),
            closing: NSRange(location: index, length: tail.end - index),
            destinationRange: tail.destinationRange,
            destination: tail.destination
        )))
        return tail.end
    }

    /// Parses `destination "title")` starting just after `(`.
    private func parseLinkTail(from start: Int) -> (destinationRange: NSRange, destination: String, end: Int)? {
        var index = start
        func skipSpaces() {
            while let c = char(index), Char.isWhitespace(c) { index += 1 }
        }
        skipSpaces()

        let destinationRange: NSRange
        if char(index) == Char.lessThan {
            let open = index
            index += 1
            while let c = char(index), c != Char.greaterThan, c != Char.lessThan {
                index += c == Char.backslash ? 2 : 1
            }
            guard index < end, char(index) == Char.greaterThan else { return nil }
            destinationRange = NSRange(location: open + 1, length: index - open - 1)
            index += 1
        } else {
            let open = index
            var depth = 0
            while let c = char(index), !Char.isWhitespace(c) {
                if c == Char.backslash, let next = char(index + 1), Char.isASCIIPunctuation(next) {
                    index += 2
                    continue
                }
                if c == Char.openParen {
                    depth += 1
                    guard depth <= Self.maximumParenthesisDepth else { return nil }
                }
                if c == Char.closeParen {
                    if depth == 0 { break }
                    depth -= 1
                }
                index += 1
            }
            guard depth == 0 else { return nil }
            destinationRange = NSRange(location: open, length: index - open)
        }

        let afterDestination = index
        skipSpaces()
        if let quote = char(index), index > afterDestination,
           quote == Char.doubleQuote || quote == Char.singleQuote || quote == Char.openParen {
            let close = quote == Char.openParen ? Char.closeParen : quote
            index += 1
            // As in CommonMark, a title in parentheses has none inside.
            while let c = char(index), c != close, c != quote {
                index += c == Char.backslash ? 2 : 1
            }
            guard char(index) == close else { return nil }
            index += 1
            skipSpaces()
        }
        guard char(index) == Char.closeParen else { return nil }
        let start = destinationRange.location - range.location
        let destination = Self.unescape(String(decoding: characters[start..<start + destinationRange.length], as: UTF16.self))
        return (destinationRange, destination, index + 1)
    }

    private static func unescape(_ string: String) -> String {
        guard string.contains("\\") else { return string }
        var result = ""
        var escaping = false
        for character in string {
            if escaping {
                if !(character.isASCII && character.isPunctuation || character.isASCII && character.isSymbol) {
                    result.append("\\")
                }
                result.append(character)
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else {
                result.append(character)
            }
        }
        if escaping { result.append("\\") }
        return result
    }

    /// Pairs the underline tags from `bottom` up. A tag without a partner stays
    /// plain text.
    private mutating func processUnderlines(bottom: Int) {
        var openings: [NSRange] = []
        for tag in tags[bottom...] {
            if !tag.isClosing {
                openings.append(tag.range)
            } else if let opening = openings.popLast() {
                let start = NSMaxRange(opening)
                guard start < tag.range.location else { continue }
                inlines.append(.underline(MarkdownUnderline(
                    opening: opening,
                    content: NSRange(location: start, length: tag.range.location - start),
                    closing: tag.range
                )))
            }
        }
    }

    /// CommonMark's "process emphasis" over the delimiters from `bottom` up.
    private mutating func processEmphasis(bottom: Int) {
        guard bottom < delimiters.count else { return }
        // Where the search for an opener ends, for each kind of closer. Below that, an
        // earlier closer of the same kind found none.
        var openersBottom = [Int](repeating: bottom, count: 18)
        var closerIndex = bottom
        while closerIndex < delimiters.count {
            let closer = delimiters[closerIndex]
            guard closer.canClose else {
                closerIndex += 1
                continue
            }
            let kind = (closer.character == Char.asterisk ? 6 : closer.character == Char.tilde ? 12 : 0) + (closer.canOpen ? 3 : 0) + closer.originalCount % 3
            var openerIndex = closer.previous
            while openerIndex >= openersBottom[kind], !delimiters[openerIndex].opens(closer) {
                openerIndex = delimiters[openerIndex].previous
            }
            guard openerIndex >= openersBottom[kind] else {
                openersBottom[kind] = closerIndex
                closerIndex += 1
                continue
            }

            let opener = delimiters[openerIndex]
            let used = opener.count >= 2 && closer.count >= 2 ? 2 : 1
            let openingRange = NSRange(location: opener.start + opener.count - used, length: used)
            let closingRange = NSRange(location: closer.start, length: used)
            let content = NSRange(location: NSMaxRange(openingRange), length: closingRange.location - NSMaxRange(openingRange))
            inlines.append(
                closer.character == Char.tilde
                    ? .strikethrough(MarkdownStrikethrough(opening: openingRange, content: content, closing: closingRange))
                    : .emphasis(MarkdownEmphasis(strong: used == 2, opening: openingRange, content: content, closing: closingRange))
            )
            delimiters[openerIndex].count -= used
            delimiters[closerIndex].count -= used
            delimiters[closerIndex].start += used
            // Those in between can't pair any more, nor can one that is used up.
            delimiters[closerIndex].previous = opener.count > used ? openerIndex : opener.previous
            if closer.count == used {
                closerIndex += 1
                if closerIndex < delimiters.count { delimiters[closerIndex].previous = delimiters[closerIndex - 1].previous }
            }
        }
    }
}

private extension MarkdownInline {
    var sortRange: NSRange {
        switch self {
        case .emphasis(let emphasis): return emphasis.range
        case .strikethrough(let strikethrough): return strikethrough.range
        case .underline(let underline): return underline.range
        case .link(let link): return link.range
        case .code(let code): return code.range
        case .escape(let range): return range
        }
    }
}

// MARK: - Characters

enum Char {
    static let hash = unichar(UInt8(ascii: "#"))
    static let equals = unichar(UInt8(ascii: "="))
    static let hyphen = unichar(UInt8(ascii: "-"))
    static let asterisk = unichar(UInt8(ascii: "*"))
    static let plus = unichar(UInt8(ascii: "+"))
    static let underscore = unichar(UInt8(ascii: "_"))
    static let period = unichar(UInt8(ascii: "."))
    static let backslash = unichar(UInt8(ascii: "\\"))
    static let openBracket = unichar(UInt8(ascii: "["))
    static let closeBracket = unichar(UInt8(ascii: "]"))
    static let openParen = unichar(UInt8(ascii: "("))
    static let closeParen = unichar(UInt8(ascii: ")"))
    static let lessThan = unichar(UInt8(ascii: "<"))
    static let greaterThan = unichar(UInt8(ascii: ">"))
    static let doubleQuote = unichar(UInt8(ascii: "\""))
    static let singleQuote = unichar(UInt8(ascii: "'"))
    static let backtick = unichar(UInt8(ascii: "`"))
    static let tilde = unichar(UInt8(ascii: "~"))
    static let exclamation = unichar(UInt8(ascii: "!"))
    static let slash = unichar(UInt8(ascii: "/"))
    static let lowercaseU = unichar(UInt8(ascii: "u"))
    static let uppercaseU = unichar(UInt8(ascii: "U"))
    static let space = unichar(UInt8(ascii: " "))
    static let tab = unichar(UInt8(ascii: "\t"))
    static let lineFeed: unichar = 0x0A
    static let carriageReturn: unichar = 0x0D
    static let paragraphSeparator: unichar = 0x2029

    static func isSpaceOrTab(_ c: unichar) -> Bool { c == space || c == tab }

    static func isDigit(_ c: unichar) -> Bool { c >= 0x30 && c <= 0x39 }

    static func isASCIIPunctuation(_ c: unichar) -> Bool {
        (0x21...0x2F).contains(c) || (0x3A...0x40).contains(c) || (0x5B...0x60).contains(c) || (0x7B...0x7E).contains(c)
    }

    static func isWhitespace(_ c: unichar) -> Bool {
        // Asking a `CharacterSet` takes far longer, and this is asked for most characters.
        if c < 0x80 { return c == space || (0x09...0x0D).contains(c) }
        guard let scalar = UnicodeScalar(c) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    /// Unicode punctuation or symbol, as CommonMark defines it.
    static func isPunctuation(_ c: unichar) -> Bool {
        if c < 0x80 { return isASCIIPunctuation(c) }
        guard let scalar = UnicodeScalar(c) else { return false }
        return CharacterSet.punctuationCharacters.contains(scalar) || CharacterSet.symbols.contains(scalar)
    }
}
