/// What happens when the notes open or are locked, and when the account changes. This is the only
/// place that says so, and in which order. The models don't listen to each other.
@MainActor
public enum AccountEvents {
    /// Call this once, before the notes open and before it is known who is signed in. Sync and
    /// letters start by themselves once both are there.
    public static func connect(
        app: AppModel, account: AccountModel, sync: SyncModel, letters: LettersModel, composers: LetterComposers
    ) {
        app.onOpen = { [weak sync, weak letters] in
            sync?.notesDidOpen()
            letters?.notesDidOpen()
        }
        // The session goes right after this.
        app.onLock = { [weak composers] in composers?.forgetAddressees() }
        app.onWindowClose = { [weak composers] in composers?.windowDidClose($0) }
        account.onChange = { [weak sync, weak letters] in
            // Everything of the old session stops here, before this returns. The notes may be about
            // to get another account's key.
            letters?.stopIfSessionChanged()
            sync?.accountDidChange()
            letters?.accountDidChange()
        }
        letters.onAccountChange = { [weak composers] in composers?.forgetAddressees() }
        letters.onRefresh = { [weak composers] in composers?.outboxDidRefresh() }
        sync.onLetters = { [weak letters] in letters?.lettersMayHaveArrived() }
        // Tests open the notes first.
        if app.notes != nil { app.onOpen() }
    }
}
