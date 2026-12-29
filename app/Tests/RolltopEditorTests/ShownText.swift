import Foundation
@testable import RolltopEditor

/// A document and what is selected in it. Tests write the selection inline: "⟨" and "⟩" are its
/// ends, and "⟨⟩" is the cursor.
struct Shown: Equatable, CustomStringConvertible {
    var source: String
    /// What is on screen, with the selection.
    var screen: String

    init(_ source: String, _ screen: String) {
        self.source = source
        self.screen = screen
    }

    var description: String { "\(source.debugDescription) shown as \(screen.debugDescription)" }
}

/// The document for Markdown with an inline selection, and where that is on screen.
func open(_ marked: String, hasTitle: Bool = false) -> (document: MarkdownDocument, selection: NSRange) {
    let string = marked as NSString
    let start = string.range(of: "⟨").location, end = string.range(of: "⟩").location - 1
    precondition(start != NSNotFound && end >= start, "mark the selection")
    let source = marked.replacingOccurrences(of: "⟨", with: "").replacingOccurrences(of: "⟩", with: "")
    let document = MarkdownDocument(source, hasTitle: hasTitle)
    let first = document.shownPlace(ofSource: start)
    return (document, NSRange(first..<max(first, document.shownPlace(ofSource: end))))
}

extension MarkdownDocument {
    /// What is on screen, without the placeholder.
    var text: String { shownText.substring(to: shownLength) }

    func shown(_ selection: NSRange) -> Shown {
        let text = text as NSString
        return Shown(
            source as String, text.substring(to: selection.location) + "⟨" + text.substring(with: selection) + "⟩"
                + text.substring(from: NSMaxRange(selection))
        )
    }

    /// Makes an edit and shows the result.
    func making(_ edit: DocumentEdit?) -> Shown? {
        guard let edit, !edit.isEmpty else { return nil }
        _ = apply(edit.range, edit.replacement)
        return shown(edit.selection)
    }

    func making(_ edit: DocumentEdit?) -> String? { (making(edit) as Shown?)?.source }
}
