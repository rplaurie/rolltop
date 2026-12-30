import AppKit
import RolltopEditor
import RolltopNotes
import SwiftUI

/// What the main pane shows. The lists are all one, because going from one to another doesn't fade.
enum PaneContent: Equatable {
    case list
    case note(UUID)
    /// A letter that is open in the mailbox.
    case letter(MailboxModel.Row.ID)
    /// The letter that the user is writing.
    case newLetter

    @MainActor
    init(_ model: NotesModel) {
        if model.isWritingLetter {
            self = .newLetter
        } else if let note = model.openNoteID {
            self = .note(note)
        } else if model.isLetterOpen, let letter = model.mailbox.openLetter {
            self = .letter(letter.row.id)
        } else {
            self = .list
        }
    }
}

/// Fades from the old content of the main pane to the new one when it changes.
struct PaneFade: NSViewRepresentable {
    let content: PaneContent
    /// How long it takes, or 0 for none.
    let duration: TimeInterval

    func makeNSView(context: Context) -> FadeView { FadeView(content: content) }

    func updateNSView(_ view: FadeView, context: Context) { view.show(content, duration: duration) }

    final class FadeView: NSView {
        private var content: PaneContent

        init(content: PaneContent) {
            self.content = content
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Not used") }

        func show(_ new: PaneContent, duration: TimeInterval) {
            guard new != content else { return }
            content = new
            // The whole window, because the open note is above both panes. What stays the same
            // looks the same during the fade.
            window?.contentView?.fadeToChanges(duration: duration)
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            // The picture of a note must not be on the lock screen.
            if newWindow == nil { window?.contentView?.endFade() }
        }
    }
}
