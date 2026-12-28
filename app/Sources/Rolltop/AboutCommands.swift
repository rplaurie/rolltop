import AppKit
import SwiftUI

/// The standard About panel, with the licence below the version.
struct AboutCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Rolltop") {
                NSApp.orderFrontStandardAboutPanel(options: [.credits: AboutLinks(bundle: .main).credits])
            }
        }
    }
}

/// What the About panel links to. scripts/bundle-app.sh puts it all in Rolltop.app, so
/// nothing is there in a bare executable (`swift run`).
struct AboutLinks {
    /// The text files open in the user's text editor.
    var licence: URL?
    var thirdPartyLicences: URL?
    /// Nil until core/Cargo.toml has a `repository`.
    var sourceCode: URL?
}

extension AboutLinks {
    init(bundle: Bundle) {
        licence = bundle.url(forResource: "Licence", withExtension: "txt")
        thirdPartyLicences = bundle.url(forResource: "Third-Party Licences", withExtension: "txt")
        sourceCode = (bundle.object(forInfoDictionaryKey: "RolltopSourceURL") as? String).flatMap(URL.init(string:))
    }

    var credits: NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.paragraphSpacing = 6
        let style: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]
        let text = NSMutableAttributedString(
            string: "Free software under the GNU Affero General Public License, version 3. It comes with no warranty.",
            attributes: style
        )
        let links = [("Licence", licence), ("Third-Party Licences", thirdPartyLicences), ("Source Code", sourceCode)]
            .compactMap { title, url in url.map { (title, $0) } }
        for (index, (title, url)) in links.enumerated() {
            text.append(NSAttributedString(string: index == 0 ? "\n" : "  ·  ", attributes: style))
            text.append(NSAttributedString(string: title, attributes: style.merging([.link: url]) { $1 }))
        }
        return text
    }
}
