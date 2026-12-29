import AppKit

/// Reads pasted or dropped content as Markdown. Rich text is converted;
/// images and files are refused.
@MainActor
enum PasteboardMarkdown {
    /// The types the editor accepts, in order of preference. No image or file
    /// types, so images can't be pasted or dropped.
    static let readableTypes: [NSPasteboard.PasteboardType] = [.markdown, .rtf, .rtfd, .html, .string]

    /// The Markdown to insert for `type`, or nil when there's nothing usable.
    static func markdown(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> String? {
        if type == .string || type == .markdown {
            return pasteboard.string(forType: type).flatMap(nonEmpty)
        }
        // RTF needs no network access, so prefer it to HTML.
        let attributed: NSAttributedString?
        if let data = pasteboard.data(forType: .rtf) {
            attributed = NSAttributedString(rtf: data, documentAttributes: nil)
        } else if let data = pasteboard.data(forType: .rtfd) {
            attributed = NSAttributedString(rtfd: data, documentAttributes: nil)
        } else if let data = pasteboard.data(forType: .html) {
            attributed = attributedString(fromHTML: data)
        } else {
            attributed = nil
        }
        guard let attributed else {
            return pasteboard.string(forType: .string).flatMap(nonEmpty)
        }
        let markdown = RichTextMarkdownConverter.hasFormatting(attributed)
            ? RichTextMarkdownConverter.markdown(from: attributed)
            : attributed.string.replacingOccurrences(of: "\u{FFFC}", with: "")
        return nonEmpty(markdown)
    }

    static func attributedString(fromHTML data: Data) -> NSAttributedString? {
        let html = String(decoding: data, as: UTF8.self)
        let safe = Data(HTMLSanitizer.removingRemoteContent(html).utf8)
        return NSAttributedString(
            html: safe,
            options: [.characterEncoding: String.Encoding.utf8.rawValue],
            documentAttributes: nil
        )
    }

    private static func nonEmpty(_ string: String) -> String? {
        string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : string
    }
}

/// Strips tags and styles that would load images or other remote resources
/// while AppKit imports pasted HTML.
enum HTMLSanitizer {
    private static let patterns: [String] = [
        #"<(script|style|iframe|object|video|audio|picture|svg|noscript|template)\b[^>]*>.*?</\1\s*>"#,
        #"<(img|image|link|meta|base|source|track|embed|input|iframe|object|video|audio|picture|svg)\b[^>]*/?>"#,
        #"url\s*\([^)]*\)"#,
        #"@import[^;]*;?"#,
    ]

    static func removingRemoteContent(_ html: String) -> String {
        var result = html
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { continue }
            result = regex.stringByReplacingMatches(
                in: result, range: NSRange(location: 0, length: (result as NSString).length), withTemplate: ""
            )
        }
        return result
    }
}
