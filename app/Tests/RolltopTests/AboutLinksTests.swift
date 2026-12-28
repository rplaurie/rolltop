import AppKit
@testable import Rolltop
import Testing

/// The licence lines in the About panel.
@Suite struct AboutLinksTests {
    private let licence = URL(filePath: "/Licence.txt")
    private let thirdParty = URL(filePath: "/Third-Party Licences.txt")

    private func links(in text: NSAttributedString) -> [String: URL] {
        var links: [String: URL] = [:]
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { link, range, _ in
            if let link = link as? URL { links[text.attributedSubstring(from: range).string] = link }
        }
        return links
    }

    @Test func linksToTheLicences() {
        let credits = AboutLinks(licence: licence, thirdPartyLicences: thirdParty).credits
        #expect(credits.string.contains("GNU Affero General Public License, version 3"))
        #expect(links(in: credits) == ["Licence": licence, "Third-Party Licences": thirdParty])
        #expect(!credits.string.contains("Source"))
    }

    @Test func linksToTheSourceCodeOnceItHasAnAddress() throws {
        let source = try #require(URL(string: "https://example.com/source"))
        let credits = AboutLinks(licence: licence, thirdPartyLicences: thirdParty, sourceCode: source).credits
        #expect(links(in: credits)["Source Code"] == source)
    }

    /// As with `swift run`.
    @Test func leavesOutWhatIsNotInTheBundle() {
        let credits = AboutLinks().credits
        #expect(links(in: credits).isEmpty)
        #expect(credits.string.hasSuffix("no warranty."))
    }
}
