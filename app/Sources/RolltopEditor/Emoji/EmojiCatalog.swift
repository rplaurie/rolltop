import Foundation

/// An emoji offered for what's been typed, with the shortcode that matched.
public struct EmojiMatch: Equatable, Sendable {
    public var emoji: String
    /// Without the colons.
    public var shortcode: String

    public init(emoji: String, shortcode: String) {
        self.emoji = emoji
        self.shortcode = shortcode
    }
}

/// The emoji and their shortcodes, and how a typed code finds them.
public struct EmojiCatalog: Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var emoji: String
        /// Lowercase, without the colons.
        public var shortcodes: [String]

        public init(emoji: String, shortcodes: [String]) {
            self.emoji = emoji
            self.shortcodes = shortcodes
        }
    }

    public let entries: [Entry]
    private let emojiByShortcode: [String: String]

    public init(entries: [Entry]) {
        self.entries = entries
        emojiByShortcode = Dictionary(
            entries.flatMap { entry in entry.shortcodes.map { ($0, entry.emoji) } },
            uniquingKeysWith: { first, _ in first }
        )
    }

    init(json: Data) throws {
        self.init(entries: try JSONDecoder().decode([Entry].self, from: json))
    }

    /// The bundled gemoji data, loaded on first use.
    public static let shared: EmojiCatalog = {
        do {
            guard let url = EditorResources.bundle.url(forResource: "emoji", withExtension: "json") else {
                throw CocoaError(.fileNoSuchFile)
            }
            return try EmojiCatalog(json: Data(contentsOf: url))
        } catch {
            assertionFailure("Can't load emoji.json: \(error)")
            return EmojiCatalog(entries: [])
        }
    }()

    /// The emoji whose shortcode is exactly `shortcode`, ignoring case.
    public func emoji(for shortcode: String) -> String? {
        emojiByShortcode[shortcode.lowercased()]
    }

    /// The emoji with a shortcode containing `query`, ignoring case.
    ///
    /// Shortcodes starting with `query` come first, then those containing it.
    /// Within each group shorter shortcodes, being closer to what was typed,
    /// come first, then catalogue order. An emoji appears once, under its
    /// best shortcode.
    public func matches(for query: String, limit: Int = 50) -> [EmojiMatch] {
        let query = query.lowercased()
        guard !query.isEmpty else { return [] }

        struct Candidate {
            var match: EmojiMatch
            var rank: (tier: Int, length: Int, index: Int)
        }
        var candidates: [Candidate] = []
        for (index, entry) in entries.enumerated() {
            let best = entry.shortcodes
                .compactMap { shortcode -> Candidate? in
                    guard shortcode.contains(query) else { return nil }
                    return Candidate(
                        match: EmojiMatch(emoji: entry.emoji, shortcode: shortcode),
                        rank: (shortcode.hasPrefix(query) ? 0 : 1, shortcode.utf8.count, index)
                    )
                }
                .min { $0.rank < $1.rank }
            if let best { candidates.append(best) }
        }
        return candidates.sorted { $0.rank < $1.rank }.prefix(limit).map(\.match)
    }
}
