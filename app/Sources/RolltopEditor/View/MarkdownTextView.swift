import AppKit

/// The editor's TextKit 2 text view. Its text storage holds the text as it shows, without
/// Markdown marks. `document` has the Markdown source, and every change goes through it.
///
/// Other UI reaches it through `MarkdownEditorController`.
open class MarkdownTextView: NSTextView {
    /// The Markdown, and how it shows.
    private(set) var document = MarkdownDocument("")

    /// Applies the live styling. Set by `configure(style:)`.
    private(set) var styler: MarkdownStyler?

    private let rowLayout = RowLayout()

    /// Whether what is typed next is bold, italic, underlined or struck through.
    var typedStyle = InlineStyle.plain

    /// Tells the toolbar what is on at the cursor.
    var onFormattingChange: ((EditorFormatting) -> Void)? {
        didSet { reportFormatting() }
    }

    /// The panel for a link's address, while it's open.
    var linkPanel: LinkPanel?

    /// Shows the address of the link under the pointer.
    private(set) var linkHover: LinkHover?

    /// Runs the `:shortcode:` emoji picker. Set by `configure(style:)`.
    private(set) var emojiPicker: EmojiPickerController?

    /// True from `shouldChangeText` to `didChangeText`, while the text and the
    /// selection can disagree.
    private var isChangingText = false
    /// True during `insertText`, which tells the emoji picker itself.
    private var isInsertingText = false
    /// Whether this looked already whether the typed character completes a mark.
    private var hasLookedForMarks = false
    /// True while this changes the text storage itself.
    private var isShowingChange = false
    /// Whether the text storage is not what the document shows, because AppKit is in the middle
    /// of something. Then it's put right afterwards.
    private var isStorageBehind = false
    /// Where to restyle after a change in several places.
    private var waitingRange: NSRange?

    /// Whether an edit is under way.
    var isEditingText: Bool { isChangingText || isInsertingText || isShowingChange }

    /// True while the text is being replaced with one that changed outside the editor.
    var isTakingInText = false

    /// Whether the mouse button is down after a click in the text, to select some of it
    /// for example.
    private(set) var isTrackingMouse = false

    /// Called for Esc when the editor itself has no use for it. Returns whether
    /// it did something.
    var onEscape: (() -> Bool)?

    /// The same for Shift-Tab.
    var onBacktab: (() -> Bool)?

    /// Whether the first line is a `TitleLine`, which stays a heading. Set it before the text.
    var hasTitle = false

    /// The place in the text that `keepingPlace` kept last.
    var readingPlace: ReadingPlace?

    /// Marks misspelled words.
    private(set) lazy var spellingChecks = SpellingChecks(textView: self, marks: rowLayout.marks)

    open override var isEditable: Bool {
        didSet { if isEditable != oldValue { spellingChecks.update() } }
    }

    /// Whether to take the keyboard focus on entering a window.
    var takesFocusInWindow = false

    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        spellingChecks.windowDidChange()
        if takesFocusInWindow, let window {
            takesFocusInWindow = false
            window.makeFirstResponder(self)
        }
    }

    public var editorStyle: EditorStyle {
        styler?.style ?? .standard
    }

    /// Configures a new text view for writing Markdown.
    func configure(style: EditorStyle) {
        // Before anything uses the text storage, because this makes another one.
        textLayoutManager?.replace(LongLineContentStorage())
        if let textLayoutManager { textLayoutManager.textSelectionNavigation = LongLineNavigation(textLayoutManager) }
        textLayoutManager?.delegate = rowLayout
        isRichText = false
        importsGraphics = false
        allowsImageEditing = false
        // AppKit would take back changes to what shows. `register` is for the source.
        allowsUndo = false
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        // `SpellingChecks` does it.
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        displaysLinkToolTips = false
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        // `updateColumn` sets the width.
        textContainer?.widthTracksTextView = false
        textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        let styler = MarkdownStyler(style: style, document: document, marks: rowLayout.marks)
        self.styler = styler
        textStorage?.delegate = styler
        applyStyle()
        emojiPicker = EmojiPickerController(textView: self)
        linkHover = LinkHover(textView: self)
    }

    // MARK: - The text

    /// The Markdown source. Setting it isn't an edit: it can't be undone and isn't reported.
    public internal(set) var markdown: String {
        get { nativeText }
        set {
            linkPanel?.close()
            linkHover?.end()
            spellingChecks.letGo()
            document = MarkdownDocument(newValue, hasTitle: hasTitle)
            styler?.document = document
            coalescing = nil
            undoManager?.removeAllActions(withTarget: self)
            isShowingChange = true
            string = document.shownText as String
            isShowingChange = false
            typedStyle = .plain
            reportFormatting()
            spellingChecks.textDidChange(byTyping: false)
        }
    }

    /// Makes a change in the document and in the text storage, as one step for undo.
    private func make(_ edit: DocumentEdit, _ kind: UndoStep.Kind, named name: String? = nil) {
        guard !edit.isEmpty else {
            setSelectedRange(edit.selection)
            return
        }
        let change = commit(edit, kind, named: name)
        show([change], selection: edit.selection)
    }

    /// Changes the document. The text storage has to follow. `before` is the selection that undo
    /// brings back, if it is not the one in the view.
    private func commit(
        _ edit: DocumentEdit, _ kind: UndoStep.Kind, before: NSRange? = nil, named name: String? = nil
    ) -> MarkdownDocument.Change {
        let old = document.source.substring(with: edit.range) as NSString
        register(UndoStep.Part(location: edit.range.location, old: old, new: edit.replacement), kind, before: before, after: edit.selection, named: name)
        return document.apply(edit.range, edit.replacement)
    }

    /// Brings the text storage in line with the document after changes to it.
    private func show(_ changes: [MarkdownDocument.Change], selection: NSRange, scrolls: Bool = true) {
        guard let textStorage, let styler else { return }
        isShowingChange = true
        styler.isWaiting = true
        textStorage.beginEditing()
        var restyled: NSRange?
        for change in changes {
            if change.range.length > 0 || change.replacement.length > 0 {
                textStorage.replaceCharacters(in: change.range, with: change.replacement as String)
            }
            // What was to be restyled before moves with the text.
            let delta = change.replacement.length - change.range.length
            restyled = restyled.map { NSUnionRange(NSRange(location: $0.location, length: max(0, $0.length + max(delta, 0))), change.restyled) }
                ?? change.restyled
        }
        styler.isWaiting = false
        if let restyled { styler.restyle(textStorage, in: NSIntersectionRange(restyled, NSRange(location: 0, length: textStorage.length))) }
        textStorage.endEditing()
        setSelectedRange(selection)
        isShowingChange = false
        didChangeText()
        typedStyle = document.typedStyle(at: selectedRange(), from: nil)
        reportFormatting()
        if scrolls { scrollRangeToVisible(selectedRange()) }
    }

    /// Makes the text storage show what the document does, if AppKit left out something: the
    /// placeholder, or marks that came or went while a character was typed in several steps.
    private func repairStorage() {
        guard let textStorage, let styler, !hasMarkedText(), !isShowingChange else { return }
        let length = document.shownLength + (document.hasPlaceholder ? 1 : 0)
        guard isStorageBehind || textStorage.length != length else { return }
        let selection = selectedRange()
        isShowingChange = true
        styler.isWaiting = true
        if isStorageBehind {
            textStorage.replaceCharacters(in: NSRange(location: 0, length: textStorage.length), with: document.shownText as String)
        } else {
            let end = NSRange(document.shownLength..<max(textStorage.length, document.shownLength))
            textStorage.replaceCharacters(in: end, with: document.hasPlaceholder ? "\u{200B}" : "")
        }
        styler.isWaiting = false
        styler.restyle(textStorage, in: isStorageBehind ? NSRange(location: 0, length: length) : NSRange(location: document.shownLength, length: 0))
        isStorageBehind = false
        setSelectedRange(selection)
        isShowingChange = false
    }

    // MARK: - Undo

    /// Changes to the source that are taken back together.
    private final class UndoStep {
        enum Kind { case typing, deleting, other }

        struct Part {
            var location: Int
            var old: NSString
            var new: NSString
        }

        var parts: [Part]
        let kind: Kind
        var before: NSRange
        var after: NSRange

        init(_ parts: [Part], _ kind: Kind, before: NSRange, after: NSRange) {
            self.parts = parts
            self.kind = kind
            self.before = before
            self.after = after
        }

        func add(_ part: Part) {
            if let last = parts.last, part.location >= last.location,
               part.location + part.old.length <= last.location + last.new.length {
                // It changes only what the last one has put there.
                let range = NSRange(location: part.location - last.location, length: part.old.length)
                parts[parts.count - 1].new = last.new.replacingCharacters(in: range, with: part.new as String) as NSString
            } else {
                parts.append(part)
            }
        }
    }

    /// The step that more typing becomes part of.
    private var coalescing: UndoStep?
    /// Whether the next change can be undone alone, although it's in the same event as the last.
    private var startsUndoStep = false

    open override var undoManager: UndoManager? {
        // AppKit would record the change to what shows, although `allowsUndo` is off.
        isAskingAppKit ? nil : delegate?.undoManager?(for: self) ?? super.undoManager
    }

    private var isAskingAppKit = false

    open override func breakUndoCoalescing() {
        coalescing = nil
    }

    private func register(_ part: UndoStep.Part, _ kind: UndoStep.Kind, before: NSRange? = nil, after: NSRange, named name: String?) {
        if let step = coalescing, step.kind == kind, kind != .other {
            step.add(part)
            step.after = after
            return
        }
        let step = UndoStep([part], kind, before: before ?? selectedRange(), after: after)
        coalescing = kind == .other ? nil : step
        register(step)
        if let name { undoManager?.setActionName(name) } else if kind == .typing { undoManager?.setActionName("Typing") }
    }

    private func register(_ step: UndoStep) {
        // The undo manager opens a group only once per event.
        if startsUndoStep, let undoManager, undoManager.groupsByEvent, undoManager.groupingLevel == 1,
           !undoManager.isUndoing, !undoManager.isRedoing {
            undoManager.endUndoGrouping()
            undoManager.beginUndoGrouping()
        }
        startsUndoStep = false
        undoManager?.registerUndo(withTarget: self) { $0.takeBack(step) }
    }

    private func takeBack(_ step: UndoStep) {
        coalescing = nil
        let back = UndoStep(
            step.parts.reversed().map { UndoStep.Part(location: $0.location, old: $0.new, new: $0.old) }, .other,
            before: step.after, after: step.before
        )
        register(back)
        show(
            back.parts.map { document.apply(NSRange(location: $0.location, length: $0.old.length), $0.new) }, selection: back.after
        )
    }

    /// Lets the changes from here on be undone alone, also in the same event.
    private func startUndoStep() {
        coalescing = nil
        startsUndoStep = true
    }

    func setStyle(_ style: EditorStyle) {
        guard let styler, styler.style != style else { return }
        keepingPlace {
            styler.style = style
            applyStyle()
        }
    }

    private func applyStyle() {
        guard let styler else { return }
        backgroundColor = styler.style.backgroundColor
        insertionPointColor = styler.style.textColor
        typingAttributes = styler.baseAttributes
        defaultParagraphStyle = styler.paragraphStyle
        if let textStorage { styler.restyleAll(textStorage) }
        updateColumn()
    }

    // MARK: - Layout

    /// The width the column has to fit in, if it isn't the view's own.
    var wrappingWidth: CGFloat? {
        didSet { if wrappingWidth != oldValue { updateColumn() } }
    }

    open override func setFrameSize(_ newSize: NSSize) {
        // The text moves under the popover. The height changes while typing.
        if newSize.width != frame.width {
            emojiPicker?.end()
            linkHover?.end()
        }
        super.setFrameSize(newSize)
        updateColumn()
    }

    /// While AppKit lays out the end of a text that doesn't fit in the window, it can make the view
    /// higher, by the space below the last paragraph. That leaves it without a range of visible
    /// text, so it takes the cursor's row for one that isn't on screen, and hides the cursor until
    /// something else changes. Once more is enough, because the height is right then.
    open override func layout() {
        super.layout()
        guard let visible = textLayoutManager?.textViewportLayoutController.viewportRange, visible.isEmpty,
              textStorage?.length ?? 0 > 0
        else { return }
        super.layout()
    }

    /// The width of the text column: about `columnWidth` characters, if they fit in `wrappingWidth`
    /// or else in `width`.
    func columnWidth(in width: CGFloat, wrappingIn wrappingWidth: CGFloat?) -> CGFloat {
        let style = editorStyle
        let column = style.textWidth + 2 * (textContainer?.lineFragmentPadding ?? 0)
        return max(0, min(column, (wrappingWidth ?? width) - 2 * style.minimumHorizontalInset)).rounded(.down)
    }

    /// The space left of the text column when it's centred in `width`.
    func columnInset(in width: CGFloat, wrappingIn wrappingWidth: CGFloat?) -> CGFloat {
        max(0, ((width - columnWidth(in: width, wrappingIn: wrappingWidth)) / 2).rounded(.down))
    }

    /// Centres the text column. A scroll bar that takes up space doesn't move it.
    private func updateColumn() {
        let width = enclosingScrollView?.frame.width ?? bounds.width
        let column = columnWidth(in: width, wrappingIn: wrappingWidth)
        if let textContainer, textContainer.size.width != column { textContainer.size.width = column }
        let inset = NSSize(width: columnInset(in: width, wrappingIn: wrappingWidth), height: editorStyle.verticalInset)
        if textContainerInset != inset { textContainerInset = inset }
    }

    // MARK: - Commands

    /// Applies a toolbar or shortcut command to the current selection.
    public func perform(_ command: EditorCommand) {
        guard isEditable, !hasMarkedText() else { return }
        if command == .link { return showLinkPanel() }
        switch document.result(of: command, in: selectedRange(), typed: typedStyle) {
        case .edit(let edit):
            startUndoStep()
            make(edit, .other)
        case .typing(let style):
            typedStyle = style
            reportFormatting()
        case .nothing:
            NSSound.beep()
        }
    }

    /// Makes a change that the document has found, as a step of its own.
    func make(_ edit: DocumentEdit?, named name: String? = nil) {
        guard isEditable, let edit else { return }
        startUndoStep()
        make(edit, .other, named: name)
    }

    /// Makes a change to the source that came from outside the editor.
    func takeIn(_ edit: TextEdit) {
        startUndoStep()
        let old = document.source.substring(with: edit.range) as NSString
        let new = edit.replacement as NSString
        register(UndoStep.Part(location: edit.range.location, old: old, new: new), .other, after: selectedRange(), named: "Change from Another Mac")
        let change = document.apply(edit.range, new)
        let start = document.shownPlace(ofSource: edit.selection.location), end = document.shownPlace(ofSource: NSMaxRange(edit.selection))
        show([change], selection: NSRange(start..<max(start, end)), scrolls: false)
        startUndoStep()
    }

    /// Replaces text as it shows. It's undoable, and the delegate hears about it.
    public func apply(_ edit: TextEdit) {
        guard isEditable,
              let change = document.edit(replacing: edit.range, with: Array(edit.replacement.utf16), typed: typedStyle)
        else { return }
        make(change, .other)
        setSelectedRange(edit.selection)
    }

    open override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isEditable, window?.firstResponder === self, let command = Self.command(for: event) {
            perform(command)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// ⌘B, ⌘I, ⌘U, ⇧⌘X, ⌘K, ⌘1 to ⌘3 and ⌘0.
    static func command(for event: NSEvent) -> EditorCommand? {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard let key = event.charactersIgnoringModifiers?.lowercased() else { return nil }
        if modifiers == [.command, .shift], key == "x" { return .strikethrough }
        guard modifiers == .command else { return nil }
        switch key {
        case "b": return .bold
        case "i": return .italic
        case "u": return .underline
        case "k": return .link
        case "0": return .heading(0)
        case "1": return .heading(1)
        case "2": return .heading(2)
        case "3": return .heading(3)
        default: return nil
        }
    }

    open override func insertNewline(_ sender: Any?) {
        guard !hasMarkedText(), isEditable else { return super.insertNewline(sender) }
        let style = typedStyle
        make(document.editForNewline(replacing: selectedRange()))
        // Bold goes on in the next line.
        typedStyle = style
        reportFormatting()
    }

    open override func insertTab(_ sender: Any?) {
        guard !hasMarkedText(), let edit = document.editIndenting(isOut: false, in: selectedRange()) else { return super.insertTab(sender) }
        make(edit)
    }

    open override func insertBacktab(_ sender: Any?) {
        guard !hasMarkedText(), let edit = document.editIndenting(isOut: true, in: selectedRange()) else {
            if hasMarkedText() || onBacktab?() != true { super.insertBacktab(sender) }
            return
        }
        make(edit)
    }

    /// Backspace, and the like, at the start of a list item takes away the bullet first. Returns
    /// whether it did.
    private func removesBlock() -> Bool {
        let selection = selectedRange()
        guard isEditable, !hasMarkedText(), selection.length == 0, let edit = document.editForBackspace(at: selection.location) else { return false }
        make(edit)
        return true
    }

    open override func deleteBackward(_ sender: Any?) {
        if !removesBlock() { super.deleteBackward(sender) }
    }

    open override func deleteBackwardByDecomposingPreviousCharacter(_ sender: Any?) {
        if !removesBlock() { super.deleteBackwardByDecomposingPreviousCharacter(sender) }
    }

    open override func deleteWordBackward(_ sender: Any?) {
        if !removesBlock() { super.deleteWordBackward(sender) }
    }

    open override func deleteToBeginningOfLine(_ sender: Any?) {
        if !removesBlock() { super.deleteToBeginningOfLine(sender) }
    }

    open override func deleteToBeginningOfParagraph(_ sender: Any?) {
        if !removesBlock() { super.deleteToBeginningOfParagraph(sender) }
    }

    // MARK: - Changes by AppKit

    open override func insertText(_ string: Any, replacementRange: NSRange) {
        let inserted = (string as? NSAttributedString)?.string ?? string as? String ?? ""
        isInsertingText = true
        hasLookedForMarks = inserted.utf16.count != 1
        super.insertText(string, replacementRange: replacementRange)
        isInsertingText = false
        repairStorage()
        // What an input method ends with is in the text already.
        if !hasLookedForMarks { completeMarks() }
        reportFormatting()
        emojiPicker?.didType(inserted)
    }

    /// Formats what the last key has completed, such as `**bold**`. Undo brings back the marks.
    private func completeMarks() {
        let selection = selectedRange()
        guard isEditable, !hasMarkedText(), selection.length == 0,
              let completed = document.editCompletingMarks(at: selection.location)
        else { return }
        make(completed.edit)
        typedStyle = completed.typed
    }

    open override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        leaveRule()
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        repairStorage()
        emojiPicker?.end()
    }

    /// A rule has no text, so what is typed there goes below it. That has to happen before an
    /// input method begins, because it counts on finding its text where it has put it.
    private func leaveRule() {
        guard isEditable, !hasMarkedText() else { return }
        let selection = selectedRange()
        guard case .rule = document.line(atRow: document.row(atShown: selection.location).row).block.kind else { return }
        if selection.length > 0, let edit = document.edit(replacing: selection, with: []) { make(edit, .typing) }
        let place = selectedRange()
        guard case .rule = document.line(atRow: document.row(atShown: place.location).row).block.kind else { return }
        make(document.editForNewline(replacing: place), .typing)
    }

    open override func unmarkText() {
        super.unmarkText()
        repairStorage()
    }

    /// Every change that AppKit makes to the text asks here first. The document changes now, and
    /// then AppKit changes the text storage. If the result would not be the same, this does it.
    open override func shouldChangeText(inRanges affectedRanges: [NSValue], replacementStrings: [String]?) -> Bool {
        // Attribute-only changes (nil strings) leave the text alone.
        isAskingAppKit = true
        let isAllowed = super.shouldChangeText(inRanges: affectedRanges, replacementStrings: replacementStrings)
        isAskingAppKit = false
        guard isAllowed, let replacementStrings, !isShowingChange else { return isAllowed }

        let length = document.shownLength
        var changes: [MarkdownDocument.Change] = []
        var expectedLength = length, isSame = true, selection = selectedRange()
        // From the end, so that the places of the others stay right.
        for (affected, string) in zip(affectedRanges.map(\.rangeValue), replacementStrings).reversed() {
            let range = NSRange(min(affected.location, length)..<min(NSMaxRange(affected), length))
            let units = Array(string.utf16)
            let isSelection = range == selectedRange() || hasMarkedText()
            let style = isSelection ? typedStyle : document.typedStyle(at: range, from: nil)
            guard let edit = document.edit(replacing: range, with: units, typed: style) else { continue }
            if units.isEmpty, affectedRanges.count == 1 { typedStyle = style }
            let isTyping = isInsertingText || hasMarkedText()
            if affectedRanges.count > 1, changes.isEmpty { startUndoStep() }
            let kind: UndoStep.Kind = affectedRanges.count > 1 || isTyping ? .typing : units.isEmpty && !isSelection ? .deleting : .other
            changes.append(commit(edit, kind, named: isTyping ? nil : affectedRanges.count > 1 ? "Replace All" : nil))
            selection = edit.selection
            expectedLength += units.count - range.length
            // The document has its own line breaks.
            if units.contains(Char.carriageReturn) || units.contains(Char.paragraphSeparator) || range != affected { isSame = false }
        }
        if affectedRanges.count > 1 { coalescing = nil }
        guard !changes.isEmpty else { return false }
        // Laying out the text once for the character and what it completes takes half the time.
        if isInsertingText, !hasLookedForMarks, !hasMarkedText(), isEditable, selection.length == 0 {
            hasLookedForMarks = true
            if let completed = document.editCompletingMarks(at: selection.location), !completed.edit.isEmpty {
                startUndoStep()
                changes.append(commit(completed.edit, .other, before: selection))
                show(changes, selection: completed.edit.selection)
                typedStyle = completed.typed
                return false
            }
        }
        if document.shownLength != expectedLength { isSame = false }
        guard isSame || hasMarkedText() else {
            show(changes, selection: selection)
            return false
        }
        if !isSame { isStorageBehind = true }
        if affectedRanges.count > 1 || !isSame {
            styler?.isWaiting = true
            waitingRange = NSRange(location: 0, length: document.shownLength)
        } else if let restyled = changes.first?.restyled {
            // The styler restyles the rows that AppKit changes. Others can look different too,
            // such as the next line of a block of code whose first one is gone.
            let start = affectedRanges[0].rangeValue.location, end = document.row(atShown: start + (replacementStrings[0] as NSString).length)
            let rows = NSRange(document.row(atShown: start).shownStart...end.shownStart + Int(document.rows[end.row].shown))
            let all = NSUnionRange(rows, restyled)
            if all != rows {
                styler?.isWaiting = true
                waitingRange = all
            }
        }
        isChangingText = true
        return true
    }

    open override func didChangeText() {
        isChangingText = false
        if let waitingRange, let textStorage {
            styler?.isWaiting = false
            self.waitingRange = nil
            if !isStorageBehind { styler?.restyle(textStorage, in: NSIntersectionRange(waitingRange, NSRange(location: 0, length: textStorage.length))) }
        }
        repairStorage()
        linkHover?.end()
        spellingChecks.textDidChange(byTyping: isInsertingText)
        super.didChangeText()
        if !isInsertingText {
            reportFormatting()
            emojiPicker?.refresh()
        }
    }

    open override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        // Not behind the placeholder, which isn't there for the user.
        let end = isEditingText || hasMarkedText() ? textStorage?.length ?? 0 : document.shownLength
        let ranges = ranges.map { value in
            let range = value.rangeValue
            guard NSMaxRange(range) > end else { return value }
            let start = min(range.location, end)
            return NSValue(range: NSRange(location: start, length: end - start))
        }
        let old = selectedRange()
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        guard !isEditingText else { return }
        let new = selectedRange()
        if new != old {
            coalescing = nil
            typedStyle = document.typedStyle(at: new, from: isTrackingMouse ? nil : old)
            if !isInsertingText { spellingChecks.selectionDidMove() }
        }
        reportFormatting()
        emojiPicker?.refresh()
    }

    private func reportFormatting() {
        guard let onFormattingChange, !hasMarkedText() else { return }
        onFormattingChange(document.formatting(at: selectedRange(), typed: typedStyle))
    }

    /// The key that `doCommand` is called for.
    private var pressedKey: NSEvent?

    open override func keyDown(with event: NSEvent) {
        pressedKey = event
        super.keyDown(with: event)
        pressedKey = nil
    }

    open override func doCommand(by selector: Selector) {
        if emojiPicker?.handle(selector) == true { return }
        if selector == #selector(cancelOperation(_:)), !hasMarkedText(), onEscape?() == true { return }
        super.doCommand(by: paragraphCommand(for: selector) ?? selector)
    }

    /// Home and End go to the edge of the paragraph while writing. By default, macOS scrolls with
    /// them, and selects with Shift. Other keys have the same commands, and keep them. If the user
    /// has bound Home and End to something else, they do that.
    private func paragraphCommand(for selector: Selector) -> Selector? {
        guard isEditable, !hasMarkedText(), let pressedKey,
              pressedKey.modifierFlags.isDisjoint(with: [.command, .option, .control])
        else { return nil }
        switch (pressedKey.specialKey, selector) {
        case (.home, #selector(scrollToBeginningOfDocument(_:))): return #selector(moveToBeginningOfParagraph(_:))
        case (.end, #selector(scrollToEndOfDocument(_:))): return #selector(moveToEndOfParagraph(_:))
        case (.home, #selector(moveToBeginningOfDocumentAndModifySelection(_:))): return #selector(moveToBeginningOfParagraphAndModifySelection(_:))
        case (.end, #selector(moveToEndOfDocumentAndModifySelection(_:))): return #selector(moveToEndOfParagraphAndModifySelection(_:))
        default: return nil
        }
    }

    open override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { emojiPicker?.end() }
        return resigned
    }

    open override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        emojiPicker?.end()
        linkPanel?.close()
    }

    // MARK: - Spelling

    /// For what AppKit itself asks the checker too, so that it's all let go of together.
    open override var spellCheckerDocumentTag: Int { spellingChecks.documentTag }

    /// While checking is on, the user's setting in macOS decides.
    open override var isAutomaticSpellingCorrectionEnabled: Bool {
        get { spellingChecks.spelling.isOn && super.isAutomaticSpellingCorrectionEnabled }
        set { super.isAutomaticSpellingCorrectionEnabled = newValue }
    }

    /// The panel's Learn button saves words outside the vault.
    open override func showGuessPanel(_ sender: Any?) {}

    /// A right click on a word selects it, and AppKit makes the menu for that.
    open override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        if let menu { adaptSpellingItems(in: menu) }
        return menu
    }

    // MARK: - Links

    open override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), let url = linkURL(at: event) {
            NSWorkspace.shared.open(url)
            return
        }
        // This returns once the button is up. Other things go on meanwhile.
        isTrackingMouse = true
        super.mouseDown(with: event)
        isTrackingMouse = false
    }

    open override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        linkHover?.pointerMoved(to: convert(event.locationInWindow, from: nil))
    }

    private func linkURL(at event: NSEvent) -> URL? {
        // Only on the text of a link. What opens is what `LinkHover` says.
        link(at: convert(event.locationInWindow, from: nil)).flatMap { LinkPolicy.openableURL(for: $0.destination) }
    }

    // MARK: - Pasteboard

    // The Markdown for Rolltop itself and as plain text, and formatted text for other apps.
    open override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.markdown, .rtf, .string] }

    open override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        let markdown = document.markdown(in: selectedRange())
        guard !markdown.isEmpty else { return false }
        switch type {
        case .markdown, .string:
            return pboard.setString(markdown, forType: type)
        case .rtf:
            let text = MarkdownText.attributedString(for: markdown, style: editorStyle, purpose: .pasteboard)
            guard let data = text.rtf(from: NSRange(location: 0, length: text.length)) else { return false }
            return pboard.setData(data, forType: .rtf)
        default:
            return false
        }
    }

    // Rich text converts to Markdown. Images and files aren't readable, so
    // they can't be pasted or dropped.
    open override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { PasteboardMarkdown.readableTypes }

    open override var acceptableDragTypes: [NSPasteboard.PasteboardType] { PasteboardMarkdown.readableTypes }

    open override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard PasteboardMarkdown.readableTypes.contains(type),
              let markdown = PasteboardMarkdown.markdown(from: pboard, type: type)
        else { return false }
        let range = rangeForUserTextChange
        guard range.location != NSNotFound else { return false }
        paste(markdown, over: range)
        return true
    }

    open override func pasteAsPlainText(_ sender: Any?) {
        guard let plain = NSPasteboard.general.string(forType: .string) else { return }
        let range = rangeForUserTextChange
        guard range.location != NSNotFound else { return }
        paste(plain, over: range)
    }

    private func paste(_ markdown: String, over range: NSRange) {
        make(document.editPasting(markdown, over: range, typed: typedStyle), named: "Paste")
    }

    // MARK: - VoiceOver

    /// Bullets, numbers and the marks of misspelled words aren't in the text, so this says them.
    open override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        guard let text = super.accessibilityAttributedString(for: range), text.length > 0 else { return nil }
        let described = NSMutableAttributedString(attributedString: text)
        document.forEachRow(in: range) { row, block, _ in
            let shown = NSIntersectionRange(row, range)
            guard shown.length > 0, NSMaxRange(shown) - range.location <= described.length else { return }
            let place = NSRange(location: shown.location - range.location, length: shown.length)
            if case .item(let marker, _) = block.kind {
                described.addAttribute(.accessibilityListItemPrefix, value: NSAttributedString(string: marker), range: place)
            }
        }
        for word in spellingChecks.marks.words(in: range) {
            let shown = NSIntersectionRange(word, range)
            guard NSMaxRange(shown) - range.location <= described.length else { continue }
            let place = NSRange(location: shown.location - range.location, length: shown.length)
            described.addAttribute(.accessibilityMarkedMisspelled, value: true, range: place)
        }
        return described
    }
}

extension NSPasteboard.PasteboardType {
    static let markdown = NSPasteboard.PasteboardType("net.daringfireball.markdown")
}
