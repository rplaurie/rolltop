import AppKit

/// What became of a text that changed outside the editor.
public enum TextReplacement: Equatable, Sendable {
    /// The editor shows the new text.
    case done
    /// Not now: the user is in the middle of something that the change would break, such
    /// as typing a character in several steps. Try again soon.
    case busy
    /// No editor shows the old text.
    case notShown
}

/// Where a text that changed outside the editor comes from, for the name of the undo step.
public enum TextOrigin: Sendable {
    case anotherMac, anotherWindow

    var undoName: String {
        switch self {
        case .anotherMac: "Change from Another Mac"
        case .anotherWindow: "Change from Another Window"
        }
    }
}

extension MarkdownTextView {
    /// Ends what an input method has begun, and keeps and reports what there is of it. AppKit
    /// reports it only once the input method is done.
    func finishComposing() {
        guard hasMarkedText() else { return }
        unmarkText()
        inputContext?.discardMarkedText()
        didChangeText()
    }

    /// Replaces `old`, if that's what this shows, without reporting it as an edit. The
    /// cursor, the selection and the scroll position stay with their text. The change is
    /// one step for undo, so that the steps before it still fit the text.
    func replaceText(_ old: String, with new: String, from origin: TextOrigin = .anotherMac) -> TextReplacement {
        guard !hasMarkedText(), !isEditingText, !isTrackingMouse,
              undoManager?.isUndoing != true, undoManager?.isRedoing != true
        else { return .busy }
        let old = shownText(for: old), new = shownText(for: new)
        guard shows(old) else { return .notShown }
        let change = TextChange(from: old, to: new)
        let selection = selectedRange()
        let start = document.sourcePlace(ofShown: selection.location), end = document.sourcePlace(ofShown: NSMaxRange(selection))
        guard let edit = change.edit(keeping: NSRange(start..<max(start, end))) else { return .done }

        emojiPicker?.end()
        linkPanel?.close()
        isTakingInText = true
        keepingPlace(movedBy: { [document] shown in
            let place = change.map(document.sourcePlace(ofShown: shown))
            return { document.shownPlace(ofSource: place) }
        }) {
            takeIn(edit, named: origin.undoName)
        }
        isTakingInText = false
        return shows(new) ? .done : .notShown
    }

    /// The whole Markdown as one of Swift's own strings. The document's is Foundation's, and reading or
    /// comparing that character by character takes many milliseconds in a long note.
    var nativeText: String {
        let source = document.source
        let capacity = source.maximumLengthOfBytes(using: String.Encoding.utf8.rawValue)
        var isComplete = false
        // `makeContiguousUTF8` alone goes character by character too.
        let text = String(unsafeUninitializedCapacity: capacity) { buffer in
            var used = 0
            var rest = NSRange()
            _ = source.getBytes(
                buffer.baseAddress, maxLength: capacity, usedLength: &used, encoding: String.Encoding.utf8.rawValue,
                options: [], range: NSRange(location: 0, length: source.length), remaining: &rest
            )
            isComplete = rest.length == 0
            return used
        }
        if isComplete { return text }
        // Half an emoji, for example, which UTF-8 can't hold.
        var repaired = source as String
        repaired.makeContiguousUTF8()
        return repaired
    }

    /// Whether this shows exactly `text`.
    func shows(_ text: String) -> Bool { nativeText.isIdentical(to: text) }

    /// The text as this shows it: with a title, if it should have one.
    func shownText(for text: String) -> String { hasTitle ? TitleLine.added(to: text) : text }
}
