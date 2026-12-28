import Foundation
import Observation
import RolltopCore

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
    private var isChangingKey = false
    /// The vault that `notes` shows, for syncing.
    @ObservationIgnored private(set) var vault: Vault?
    /// Called when the vault has opened, also if it was open before.
    @ObservationIgnored var onOpen: () -> Void = {}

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
        guard notes == nil, !isChangingKey else { return }
        do {
            let vault = try opener.open()
            self.vault = vault
            state = .ready(NotesModel(vault: vault))
        } catch {
            state = .failed(error)
            return
        }
        onOpen()
    }

    /// The key of the notes on this Mac, for a new account.
    func vaultKey() throws(AccountFailure) -> Data {
        do {
            // Without open notes, the stored key may be a wrong one.
            if case .failed(let error) = state { throw error }
            guard notes != nil, let key = try opener.currentKey() else { throw VaultOpenError.missingKey }
            return key
        } catch let error as VaultOpenError {
            throw .vault(error)
        } catch {
            throw .vault(.storage(error.localizedDescription))
        }
    }

    /// Moves the notes on this Mac to an account's vault key. The notes close while that
    /// happens and then open again, also if it fails.
    ///
    /// A sync that is still running can't get in the way: it only has the `Vault` that is
    /// closed here, and stops when it next needs it.
    func useVaultKey(_ key: Data) async throws(AccountFailure) {
        guard !isChangingKey else { throw .busy }
        if let notes {
            if (try? opener.currentKey()) == key { return }
            guard notes.closeVault() else { throw .unsavedNote }
        }
        let openNote = notes?.openNoteID
        state = .opening
        vault = nil
        isChangingKey = true
        let opener = opener
        let failure = await Task.detached { () -> VaultOpenError? in
            do throws(VaultOpenError) {
                try opener.changeKey(to: key)
                return nil
            } catch {
                return error
            }
        }.value
        isChangingKey = false
        open()
        if let openNote { notes?.openNote(openNote) }
        if let failure { throw .vault(failure) }
        if case .failed(let error) = state { throw .vault(error) }
    }
}
