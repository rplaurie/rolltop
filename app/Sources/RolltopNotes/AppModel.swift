import Foundation
import Observation

/// Opens the vault and holds the notes, or the reason there are none to show.
@MainActor
@Observable
public final class AppModel {
    public enum State {
        case opening
        case ready(NotesModel)
        case failed(VaultOpenError)
    }

    public private(set) var state: State = .opening
    public let opener: VaultOpener

    public init(opener: VaultOpener = .standard) {
        self.opener = opener
    }

    /// The notes, once the vault is open.
    public var notes: NotesModel? {
        if case .ready(let notes) = state { return notes }
        return nil
    }

    /// Opens the vault. Call it again to retry after a failure.
    public func open() {
        guard notes == nil else { return }
        do {
            state = .ready(NotesModel(vault: try opener.open()))
        } catch {
            state = .failed(error)
        }
    }
}
