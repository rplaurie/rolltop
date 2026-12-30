import AppKit
import RolltopCore
@testable import Rolltop
@testable import RolltopEditor
@testable import RolltopNotes
@testable import RolltopTestSupport
import SwiftUI
import Testing

/// Opening and closing a note, and hiding the sidebar next to one, in a window that is off the screen.
@MainActor
@Suite(.serialized) struct TransitionTests {
    private let directory: TemporaryDirectory
    private let domain = SettingsDomain()
    private let model: NotesModel
    private let settings: AppearanceSettings
    private let note: UUID
    private let other: UUID

    init() throws {
        directory = try TemporaryDirectory()
        let vault = try Vault.open(path: directory.url.appending(path: "vault.sqlite").path, key: Data(repeating: 1, count: 32))
        let line = String(repeating: "The path down to the water was steeper than we remembered. ", count: 5)
        note = try vault.createNote(
            parentId: nil, title: "Long", body: "# Long\n\n" + (1...80).map { "\($0). \(line)" }.joined(separator: "\n\n")
        ).id
        other = try vault.createNote(parentId: nil, title: "Other", body: "# Other").id
        model = NotesModel(vault: vault, defaults: domain.defaults)
        settings = AppearanceSettings(defaults: domain.defaults, setAppearance: { _ in })
    }

    private func open(width: CGFloat = 1100, reducesMotion: Bool = false) async throws -> KeyWindow {
        let window = try await KeyWindow.open(
            MainWindow(model: model, settings: settings, focusMode: FocusMode())
                .environment(\._accessibilityReduceMotion, reducesMotion),
            width: width, height: 600
        )
        window.styleMask.insert([.fullSizeContentView, .resizable])
        window.setContentSize(NSSize(width: width, height: 600))
        try await settle(window)
        return window
    }

    /// Longer than any of the animations, and until they have ended: on a busy Mac or a locked
    /// screen, they take longer than they should. How long that is, they say themselves.
    private func settle(_ window: KeyWindow) async throws {
        #expect(animations(in: window).allSatisfy { $0.duration <= 0.3 })
        for _ in 0..<4 { try await window.settle() }
        try await wait { !isMoving(window) }
    }

    private func isFading(_ window: NSWindow) -> Bool { window.contentView?.isFading == true }

    /// Whether anything in the window moves or fades, besides the cursor and what AppKit does itself.
    private func isMoving(_ window: NSWindow) -> Bool { !animations(in: window).isEmpty }

    private func animations(in window: NSWindow) -> [CAAnimation] {
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return all(window.contentView!.superview!).compactMap(\.layer).flatMap { layer in
            (layer.animationKeys() ?? []).filter { $0 == kCATransition || $0.hasPrefix("slide") }.compactMap(layer.animation(forKey:))
        }
    }

    private func editor(in window: NSWindow) throws -> MarkdownTextView {
        try #require(window.firstResponder as? MarkdownTextView)
    }

    /// Where the text begins in the window.
    private func left(_ editor: MarkdownTextView) -> CGFloat {
        editor.convert(NSPoint(x: editor.textContainerInset.width, y: 0), to: nil).x
    }

    // MARK: Opening and closing

    @Test func aNoteTakesKeysWhileItFadesIn() async throws {
        let window = try await open()
        defer { window.close() }
        #expect(!isFading(window))
        model.openNote(other)
        window.layoutIfNeeded()
        #expect(isFading(window))
        let editor = try editor(in: window)
        // Nothing of it waits for the end of the fade.
        #expect(editor.string == "Other")
        editor.insertText("An", replacementRange: NSRange(location: 0, length: 0))
        #expect(model.text == "# AnOther")
        try await settle(window)
        #expect(!isMoving(window))
        #expect(window.firstResponder === editor)

        model.closeNote()
        window.layoutIfNeeded()
        #expect(isFading(window))
        try await settle(window)
        #expect(!isMoving(window))
        #expect(model.focusedPane == .noteList)
    }

    /// Another note during the fade is there at once, and there is only ever one fade.
    @Test func goingOnQuicklyEndsTheFade() async throws {
        let window = try await open()
        defer { window.close() }
        for (id, fades) in [(note, true), (other, false), (note, true), (other, false)] {
            model.openNote(id)
            window.layoutIfNeeded()
            #expect(isFading(window) == fades)
        }
        #expect(try editor(in: window).string == "Other")
        try await settle(window)
        #expect(!isMoving(window))
        #expect(model.openNoteID == other)
    }

    @Test func theArrowKeysAndFoldersDoNotFade() async throws {
        let window = try await open()
        defer { window.close() }
        for change in [{ model.moveSelection(by: 1) }, { model.moveSelection(by: 1) }, { model.selectSidebar(.recentNotes) }, { model.searchText = "o" }] {
            change()
            window.layoutIfNeeded()
            #expect(!isFading(window))
        }
    }

    /// Another Mac's change to the open note is a new text, but not another note.
    @Test func aChangeFromAnotherMacDoesNotFade() {
        #expect(PaneContent(model) == .list)
        model.openNote(note)
        #expect(PaneContent(model) == .note(note))
        let view = PaneFade.FadeView(content: .note(note))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.wantsLayer = true
        window.contentView?.addSubview(view)
        view.show(.note(note), duration: 1)
        #expect(!isFading(window))
        view.show(.list, duration: 1)
        #expect(isFading(window))
        // As when the notes are locked. Their picture would still show.
        view.removeFromSuperview()
        #expect(!isFading(window))
    }

    // MARK: The sidebar

    @Test func theTextMovesWithTheSidebarAndIsNotLaidOutAgain() async throws {
        model.openNote(note)
        let window = try await open()
        defer { window.close() }
        let editor = try editor(in: window), count = LayoutCount(editor, at: 3000)
        editor.setSelectedRange(NSRange(location: 3000, length: 4))
        editor.scrollRangeToVisible(editor.selectedRange())
        try await settle(window)
        let start = left(editor), scrolled = editor.visibleRect.minY
        #expect(scrolled > 500)
        count.reset()

        model.sidebar.isShown = false
        window.layoutIfNeeded()
        // The first frame.
        #expect(abs(left(editor) - start) <= 1)
        try await count.watch(window)
        #expect(abs(left(editor) - (start - 105)) <= 1)
        #expect(count.widths == 0)
        #expect(count.layouts == 0)
        #expect(editor.visibleRect.minY == scrolled)
        #expect(editor.selectedRange() == NSRange(location: 3000, length: 4))
        #expect(window.firstResponder === editor)
        #expect(!isMoving(window))
    }

    @Test func aNarrowWindowWrapsTheTextOnce() async throws {
        model.openNote(note)
        let window = try await open(width: 760)
        defer { window.close() }
        let editor = try editor(in: window), count = LayoutCount(editor, at: 3000)
        editor.setSelectedRange(NSRange(location: 3000, length: 4))
        editor.scrollRangeToVisible(editor.selectedRange())
        try await settle(window)
        func height() throws -> CGFloat { try #require(editor.lineFrame(at: 3000)).minY - editor.visibleRect.minY }
        let start = left(editor), before = try height()
        for isShown in [false, true] {
            count.reset()
            model.sidebar.isShown = isShown
            window.layoutIfNeeded()
            if !isShown { #expect(abs(left(editor) - start) <= 1) }
            try await count.watch(window)
            #expect(count.widths == 1)
            #expect(count.layouts == 1)
            #expect(abs(try height() - before) <= 1)
            #expect(editor.selectedRange() == NSRange(location: 3000, length: 4))
            #expect(window.firstResponder === editor)
        }
        #expect(abs(left(editor) - start) <= 1)
    }

    @Test(arguments: [1100, 760] as [CGFloat])
    func turningBackHalfwayEndsWhereItBegan(width: CGFloat) async throws {
        model.openNote(note)
        let window = try await open(width: width)
        defer { window.close() }
        let editor = try editor(in: window), start = left(editor)
        for isShown in [false, true, false, true] {
            model.sidebar.isShown = isShown
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        try await settle(window)
        #expect(abs(left(editor) - start) <= 1)
        #expect(!isMoving(window))
        model.sidebar.isShown = false
        window.layoutIfNeeded()
        // Closing the note meanwhile leaves the list, over the whole window.
        model.closeNote()
        try await settle(window)
        #expect(!isMoving(window))
        #expect(model.focusedPane == .noteList)
    }

    /// The toolbar's buttons are at their new places at once, and fade over.
    @Test func theToolbarFades() async throws {
        model.openNote(note)
        let window = try await open()
        defer { window.close() }
        func toolbar(_ view: NSView) -> NSView? {
            view.className == "NSToolbarView" ? view : view.subviews.lazy.compactMap(toolbar).first
        }
        let view = try #require(toolbar(window.contentView!.superview!))
        model.sidebar.isShown = false
        window.layoutIfNeeded()
        #expect(view.isFading)
        try await settle(window)
        #expect(!view.isFading)
    }

    // MARK: Reduce Motion

    @Test(arguments: [1100, 760] as [CGFloat])
    func nothingMovesWithReduceMotion(width: CGFloat) async throws {
        let window = try await open(width: width, reducesMotion: true)
        defer { window.close() }
        model.openNote(note)
        window.layoutIfNeeded()
        #expect(!isMoving(window))
        let editor = try editor(in: window)
        try await settle(window)
        model.sidebar.isShown = false
        window.layoutIfNeeded()
        #expect(!isMoving(window))
        let new = left(editor)
        try await settle(window)
        #expect(left(editor) == new)
        #expect(new < 300)
        model.closeNote()
        window.layoutIfNeeded()
        #expect(!isMoving(window))
    }
}

/// Counts how often a text view's text gets another width, and is laid out again.
@MainActor
private final class LayoutCount {
    private(set) var widths = 0
    private(set) var layouts = 0
    private let view: MarkdownTextView
    private let character: Int
    private var line: NSTextLineFragment?
    private var observation: NSKeyValueObservation?

    /// Looks at the line with `character`.
    init(_ view: MarkdownTextView, at character: Int) {
        self.view = view
        self.character = character
        observation = view.textContainer!.observe(\.size, options: [.old, .new]) { [weak self] _, change in
            MainActor.assumeIsolated { if change.oldValue != change.newValue { self?.widths += 1 } }
        }
        reset()
    }

    func reset() {
        look()
        (widths, layouts) = (0, 0)
    }

    /// Call this in each frame. TextKit makes new lines whenever it lays out text.
    func look() {
        guard let manager = view.textLayoutManager,
              let location = manager.location(manager.documentRange.location, offsetBy: character),
              let new = manager.textLayoutFragment(for: location)?.textLineFragments.first
        else { return }
        if new !== line { layouts += 1 }
        line = new
    }

    /// Looks at all frames of an animation.
    func watch(_ window: NSWindow) async throws {
        let end = ContinuousClock.now + .milliseconds(400)
        while .now < end {
            window.layoutIfNeeded()
            look()
            try await Task.sleep(for: .milliseconds(4))
        }
    }
}
