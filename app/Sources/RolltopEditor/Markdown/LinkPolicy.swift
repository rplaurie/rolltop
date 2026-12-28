import Foundation

/// Which link destinations ⌘-click opens. Notes can contain text from other
/// people, so only web and mail links open; `file:` and app URL schemes don't.
public enum LinkPolicy {
    public static let allowedSchemes: Set<String> = ["http", "https", "mailto"]

    /// The URL to open for a Markdown link destination, or nil to refuse it.
    /// A bare `www.` or `example.com/...` destination opens over HTTPS.
    public static func openableURL(for destination: String) -> URL? {
        let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() {
            guard allowedSchemes.contains(scheme) else { return nil }
            if scheme == "mailto" { return url }
            return url.host?.isEmpty == false ? url : nil
        }
        // No scheme: treat it as a web address if it starts with a host name.
        let host = trimmed.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        guard host.contains("."), !host.hasPrefix("."), !host.contains(where: \.isWhitespace) else { return nil }
        return URL(string: "https://" + trimmed)
    }
}
