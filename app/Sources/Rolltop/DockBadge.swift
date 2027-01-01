import Observation
import RolltopNotes

/// Shows how many letters are unread on the app's icon in the Dock, as a plain number.
/// There is no badge if there are none, or while nobody is signed in, which includes locked
/// notes.
///
/// This needs no permission for notifications, which Rolltop never asks for. Others report that
/// macOS hides its own badge without it, but `DockIcon` draws the number as part of the icon.
@MainActor
final class DockBadge {
    private let letters: LettersModel
    private let show: (String?) -> Void

    /// `show` puts a label on the icon, or takes it away. This follows the letters for as long
    /// as it exists.
    init(letters: LettersModel, show: @escaping (String?) -> Void) {
        self.letters = letters
        self.show = show
        update()
    }

    private func update() {
        let count = withObservationTracking {
            // Letters stay on this Mac after signing out.
            letters.hasAccount ? letters.unreadCount : 0
        } onChange: { [weak self] in
            // This comes just before the change.
            Task { @MainActor in self?.update() }
        }
        show(count > 0 ? "\(count)" : nil)
    }
}
