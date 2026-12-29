import Foundation
import Observation
import RolltopCore

/// Decides when to exchange letters with the server, and says what became of them. The Rust
/// core sends, receives and stores them, and `MailboxModel` shows them.
///
/// Only one exchange runs at a time. What asks for another one meanwhile gets it afterwards.
/// One that has to end at once is abandoned: it can't use the vault any more.
///
/// The outbox, the key changes and the Macs are read together, off the main thread. What is shown
/// and what is decided come from the same look, and one that fails changes neither.
///
/// Without an account this never does anything.
@MainActor
@Observable
public final class LettersModel {
    /// What the main window asks the user about letters.
    public enum Sheet: Identifiable {
        case turnOn
        case keyChange(KeyChange)
        case macs

        public var id: String {
            switch self {
            case .turnOn: "turnOn"
            case .keyChange(let change): "\(ObjectIdentifier(change))"
            case .macs: "macs"
            }
        }
    }

    private struct Current {
        let session: AccountSession
        let vault: Vault
        let letters: any LettersProtocol
    }

    private struct Running {
        let session: AccountSession
        /// Stops the exchange and goes on without waiting for it.
        let abandon: () -> Void
    }

    /// The outbox of this account, as the last successful look found it. Nil before that.
    public private(set) var outbox: Outbox?
    /// The letters that haven't been sent, oldest first.
    public var waiting: [WaitingLetter] { outbox?.letters ?? [] }
    /// Whose key has changed, for the user to decide.
    public private(set) var keyChanges: [KeyChange] = []
    /// The Macs that get the account's letters. Empty if letters are off on this one.
    public private(set) var macs: [MacWithLetters] = []
    /// Why the last exchange stopped early. Nil if it didn't.
    public private(set) var problem: LettersError?
    public var sheet: Sheet?
    /// Letters that need the user, who has seen that.
    private var seenReturned: Set<UUID> = []

    private var task: Task<Void, Never>?
    /// What the last exchange left on the server.
    private var left: LettersReport?
    private var malformed = 0
    /// Until the user has seen it. This is saved, because the core reports a Mac only once.
    private var addedMacs: [Int] = []

    /// The account that everything here is about.
    @ObservationIgnored private var accountID: String?
    /// Called when someone else is signed in, or nobody any more.
    @ObservationIgnored var onAccountChange: () -> Void = {}
    /// Called after a look at the outbox.
    @ObservationIgnored var onRefresh: () -> Void = {}
    @ObservationIgnored private var current: Current?
    /// Looks at the outbox until nobody has asked for another look.
    @ObservationIgnored private var reading: Task<Void, Never>?
    /// Goes up each time someone asks. What an earlier look finds is out of date.
    @ObservationIgnored private var asked = 0
    /// The number of the look that `outbox` is from.
    @ObservationIgnored private var outboxNumber = 0
    /// Why the last look at the outbox failed. Nil if it didn't.
    @ObservationIgnored private(set) var outboxFailure: LettersError?
    /// The session that the next two are about.
    @ObservationIgnored private var session: AccountSession?
    /// The number of a look after which each letter was in the outbox.
    @ObservationIgnored private var wasWaiting: [UUID: Int] = [:]
    @ObservationIgnored private var discarded: Set<UUID> = []
    /// Whether an exchange has put letters into the vault that aren't shown yet.
    @ObservationIgnored private var hasNewLetters = false
    /// Whether another Mac may have accepted one of `keyChanges`.
    @ObservationIgnored private var mayBeAccepted = false
    @ObservationIgnored private var running: Running?
    @ObservationIgnored private var isNextWanted = false
    @ObservationIgnored private var retryTimer: (any ScheduledAction)?
    @ObservationIgnored private var failures = 0
    /// The server has said how long to wait, and `retryTimer` does.
    @ObservationIgnored private let rateLimit: RateLimit
    /// An exchange during that could turn on letters again.
    @ObservationIgnored private var isRemovingMac = false
    /// The user has to sign in again before this session is of any use.
    @ObservationIgnored private var deadSession: AccountSession?
    @ObservationIgnored private var wasOnline = true

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let account: AccountModel
    @ObservationIgnored private let make: (Vault, AccountSession) -> (any LettersProtocol)?
    @ObservationIgnored private let scheduler: any Scheduler
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let jitter: ClosedRange<Double>
    @ObservationIgnored private let now: () -> Date

    /// Make this before the account is restored, like `sync`, which also tells it about new
    /// letters. `make` gives the letters of a session.
    public init(
        app: AppModel,
        account: AccountModel,
        sync: SyncModel,
        make: @escaping (Vault, AccountSession) -> (any LettersProtocol)?,
        scheduler: any Scheduler = TaskScheduler(),
        defaults: UserDefaults = .standard,
        jitter: ClosedRange<Double> = 1...1.25,
        now: @escaping () -> Date = { .now }
    ) {
        self.app = app
        self.account = account
        self.make = make
        self.scheduler = scheduler
        rateLimit = RateLimit(scheduler: scheduler)
        self.defaults = defaults
        self.jitter = jitter
        self.now = now
        // `sync` listens to these two already, and comes first.
        app.onOpen = { [weak self, onOpen = app.onOpen] in
            onOpen()
            self?.notesDidOpen()
        }
        account.onChange = { [weak self, onChange = account.onChange] in
            // First, because the vault may be about to get another account's key.
            self?.stopIfSessionChanged()
            onChange()
            self?.accountDidChange()
        }
        sync.onLetters = { [weak self] in self?.start() }
        if app.notes != nil { notesDidOpen() }
    }

    // MARK: What to show

    public var hasAccount: Bool { account.session != nil }

    /// Whether this Mac gets letters.
    public var isTurnedOn: Bool { !macs.isEmpty }

    public var needsPassword: Bool { hasAccount && problem == .NeedsPassword }

    /// How many letters haven't been read. The one place for this number.
    public var unreadCount: Int { app.notes?.mailbox.unreadCount ?? 0 }

    /// What to say above the letters. Sending and receiving have some in common.
    public func notices(for mailbox: LetterMailbox) -> [LettersNotice] {
        guard hasAccount else { return [.noAccount] }
        var notices: [LettersNotice] = []
        switch problem {
        case .NeedsPassword: notices.append(.needsPassword)
        case .TooManyMacs: notices.append(.tooManyMacs)
        case .SignedOut: notices.append(.signedOut)
        default: break
        }
        if !addedMacs.isEmpty { notices.append(.addedMacs(addedMacs)) }
        notices += keyChanges.enumerated().map { .keyChanged(name: $1.name(), index: $0) }
        guard mailbox == .inbox, let left else { return notices }
        for (count, notice) in [
            (Int(left.unverified), LettersNotice.unverified), (Int(left.unreadable), LettersNotice.unreadable),
            (Int(left.tooNew), LettersNotice.tooNew), (Int(left.tooOld), LettersNotice.tooOld),
            (malformed, LettersNotice.malformed),
        ] where count > 0 {
            notices.append(notice(count))
        }
        return notices
    }

    /// Why a letter hasn't been sent yet, and what happens next.
    public func status(of letter: WaitingLetter, dates: NoteDates = NoteDates()) -> String {
        let name = letter.recipientName.isEmpty ? "The recipient" : "“\(letter.recipientName)”"
        switch letter.status {
        case .noSuchPerson:
            return "Not sent. Nobody has this name and address, or they haven’t turned on letters."
        case .keyChanged:
            return "Not sent. The key of \(LettersNotice.person(letter.recipientName)) has changed, and you haven’t accepted the new one."
        case .tooManyTries(let until):
            return "Not sent yet, after too many tries. Rolltop tries again \(dates.time(ofRetry: until))."
        case .mailboxFull(let until):
            return "Not sent yet. \(name) has too many unread letters waiting. Rolltop tries again \(dates.time(ofRetry: until))."
        case .waiting:
            if task != nil { return "Sending…" }
            switch problem {
            case .Offline: return "Waiting to be sent. It goes out when you’re online."
            case .NeedsPassword: return "Waiting to be sent. It goes out once you’ve turned on letters on this Mac."
            case .TooManyMacs: return "Waiting to be sent. Your account has letters on too many Macs."
            case .SignedOut: return "Waiting to be sent. It goes out once you’ve signed in again."
            default: return "Waiting to be sent. Rolltop tries again by itself."
            }
        }
    }

    /// A letter that stays in Sent until the user does something, for the main window to say so.
    /// It can come back long after the user sent it. Nil once they have seen it.
    public var returned: WaitingLetter? { waiting.first { Self.needsUser($0) && !seenReturned.contains($0.id) } }

    public func dismissReturned(_ id: UUID) { seenReturned.insert(id) }

    private static func needsUser(_ letter: WaitingLetter) -> Bool {
        letter.status == .noSuchPerson || letter.status == .keyChanged
    }

    /// The user has seen that these Macs get letters.
    public func dismissAddedMacs() { keep(addedMacs: []) }

    public func dismissMalformed() { malformed = 0 }

    /// What has become of a letter in the outbox. Nothing else can say that one was sent.
    public func delivery(of id: UUID) -> LetterDelivery {
        if discarded.contains(id) { return .discarded }
        if let letter = waiting.first(where: { $0.id == id }) { return .waiting(letter) }
        guard let outbox, outbox.unreadable == 0, let number = wasWaiting[id], outboxNumber > number else { return .unknown }
        return .sent
    }

    /// Whether an exchange is running, for tests.
    var isExchanging: Bool { task != nil }
    /// Whether nothing is running, for tests.
    var isIdle: Bool { task == nil && reading == nil }

    // MARK: Writing

    /// Puts a letter in the outbox and sends it.
    func write(to recipient: LetterRecipient, title: String, body: String) throws(LettersError) -> UUID {
        let id = try use { try $0.write(to: recipient, title: title, body: body) }
        wasWaiting[id] = asked
        refresh()
        start(.user)
        return id
    }

    /// Tries a letter again at once.
    public func retry(_ id: UUID) {
        do {
            try use { try $0.retry(id: id) }
            if var outbox, let index = outbox.letters.firstIndex(where: { $0.id == id }) {
                outbox.letters[index].status = .waiting
                show(outbox)
            }
        } catch .NotFound {
            // It isn't there any more, as `refresh` finds out.
        } catch {
            app.notes?.mailbox.errorMessage = error.message
        }
        refresh()
        start(.user)
    }

    /// Deletes a letter that hasn't been sent.
    func discard(_ id: UUID) throws(LettersError) {
        defer { refresh() }
        do {
            try use { try $0.discard(id: id) }
        } catch .NotFound {
            return
        }
        discarded.insert(id)
        if var outbox {
            outbox.letters.removeAll { $0.id == id }
            show(outbox)
        }
    }

    /// The Markdown of a letter that hasn't been sent.
    func body(of id: UUID) throws(LettersError) -> String { try use { try $0.outboxBody(id: id) } }

    // MARK: Keys, passwords and Macs

    /// Trusts someone's new key, after the user has checked it with them.
    public func accept(_ change: KeyChange) throws(LettersError) {
        defer { refresh() }
        try use { try $0.acceptKey(change: change) }
        app.notes?.takeInLetters()
        start(.user)
    }

    /// Turns on letters on this Mac.
    public func turnOn(password: String) async throws(LettersError) {
        try await unlock(password: password)
        start(.user)
        await task?.value
        if !isTurnedOn { throw problem ?? .Unavailable }
    }

    /// Checks the password, so that the next exchange can turn on letters.
    func unlock(password: String) async throws(LettersError) {
        guard let current = currentLetters() else { throw .SignedOut }
        do {
            try await current.letters.turnOn(password: password)
        } catch {
            throw error as? LettersError ?? .UnexpectedAnswer
        }
    }

    /// Turns off letters on one of the user's Macs, and signs it out unless it's this one.
    public func removeMac(_ number: UInt8, password: String) async throws(LettersError) {
        guard !isRemovingMac, let current = currentLetters() else { throw .Stopped }
        isRemovingMac = true
        // One that has begun could still have the key that turns on letters.
        isNextWanted = false
        await task?.value
        await reading?.value
        let isThisMac = macs.contains { $0.number == number && $0.isThisMac }
        var failure: LettersError?
        do {
            try await current.letters.removeMac(number: number, password: password, observer: VaultObserver {})
            // Only if this is still about the same account.
            if current.session == account.session {
                if isThisMac { problem = .NeedsPassword }
                macs = isThisMac ? [] : macs.filter { $0.number != number }
                keep(addedMacs: addedMacs.filter { $0 != Int(number) })
            }
        } catch {
            failure = error as? LettersError ?? .UnexpectedAnswer
        }
        await refresh().value
        isRemovingMac = false
        // Without this Mac's letters, only the password helps. Removing another Mac may
        // have made room for this one.
        if !needsPassword { start() }
        if let failure { throw failure }
    }

    /// Turns off letters on this Mac.
    func turnOffHere(password: String) async throws(LettersError) {
        await reading?.value
        guard let mac = macs.first(where: \.isThisMac) else { return }
        try await removeMac(mac.number, password: password)
    }

    // MARK: When to exchange

    public func macDidWake() {
        abandon()
        start(.mac)
    }

    /// Call this with every change of the Mac's network.
    public func networkDidChange(isOnline: Bool) {
        let isBack = isOnline && !wasOnline
        wasOnline = isOnline
        if isBack { abandon() }
        if isBack || isOnline && isOffline { start(.mac) }
    }

    private var isOffline: Bool {
        if case .Offline = problem { return true }
        return false
    }

    private func notesDidOpen() {
        if let mailbox = app.notes?.mailbox {
            mailbox.readWaiting = { [weak self] id in
                guard let self else { throw LettersError.NotFound }
                return try body(of: id)
            }
            mailbox.discardWaiting = { [weak self] id in try self?.discard(id) }
            mailbox.onSync = { [weak self] in self?.didSync() }
            // After a move to another key, these are other notes with the same outbox.
            mailbox.waiting = waiting
        }
        refresh()
        start(.mac)
    }

    /// Another of the user's Macs may have accepted a key that letters wait for.
    private func didSync() {
        guard !keyChanges.isEmpty else { return }
        mayBeAccepted = true
        refresh()
    }

    private func stopIfSessionChanged() {
        if let running, running.session != account.session { abandon() }
    }

    private func accountDidChange() {
        if deadSession != account.session { deadSession = nil }
        let isNewSession = account.session != session
        if isNewSession {
            session = account.session
            wasWaiting = [:]
            discarded = []
        }
        if account.session?.accountId != accountID {
            accountID = account.session?.accountId
            onAccountChange()
            current = nil
            cancelRetry()
            failures = 0
            problem = nil
            left = nil
            malformed = 0
            sheet = nil
            addedMacs = account.session.flatMap { defaults.array(forKey: Self.addedMacsKey($0)) as? [Int] } ?? []
            show(nil)
            outboxFailure = nil
            if !keyChanges.isEmpty { keyChanges = [] }
            mayBeAccepted = false
            if !macs.isEmpty { macs = [] }
        }
        if isNewSession, account.session != nil { refresh() }
        if account.session != nil, !account.isWorking { start(.mac) }
    }

    /// Goes on without waiting for a running exchange. The old `Letters` can only wait for
    /// an answer that nobody needs any more.
    private func abandon() {
        guard let running else { return }
        current = nil
        running.abandon()
    }

    // MARK: Exchanging

    private func currentLetters() -> Current? {
        guard let session = account.session, let vault = app.vault else { return nil }
        if let current, current.session == session, current.vault === vault { return current }
        current = make(vault, session).map { Current(session: session, vault: vault, letters: $0) }
        return current
    }

    private func use<T>(_ work: (any LettersProtocol) throws -> T) throws(LettersError) -> T {
        guard let current = currentLetters() else { throw account.session == nil ? .SignedOut : .Stopped }
        do {
            return try work(current.letters)
        } catch {
            throw error as? LettersError ?? .UnexpectedAnswer
        }
    }

    private func isUpToDate(_ other: Current) -> Bool {
        other.session == account.session && other.vault === app.vault
    }

    // MARK: Looking at the outbox

    /// Looks again at what is waiting on this Mac. Wait for the task to have the result.
    @discardableResult
    private func refresh() -> Task<Void, Never> {
        asked += 1
        if let reading { return reading }
        let task = Task { [weak self] () -> Void in await self?.read() }
        reading = task
        return task
    }

    private func read() async {
        var number: Int
        repeat {
            number = asked
            var found: LettersReading?
            // There is no vault for a moment while the notes move to another key. Opening them
            // asks again.
            if let current = currentLetters() {
                let letters = current.letters
                found = await Task.detached(priority: .userInitiated) { LettersReading(letters) }.value
                // It says nothing about what has happened since, or about another account.
                if number != asked || !isUpToDate(current) { found = nil }
            }
            // Together with the outbox, so that a letter that was sent doesn't show twice.
            if hasNewLetters {
                hasNewLetters = false
                app.notes?.takeInLetters()
            }
            if let found { take(found, number: number) }
        } while number != asked
        reading = nil
    }

    private func take(_ found: LettersReading, number: Int) {
        switch found.outbox {
        case .success(let new):
            outboxFailure = nil
            outboxNumber = number
            for letter in new.letters where wasWaiting[letter.id] == nil { wasWaiting[letter.id] = number }
            show(new)
        case .failure(let error): outboxFailure = error
        }
        if case .success(let new) = found.macs, new != macs { macs = new }
        if case .success(let new) = found.keyChanges {
            let wasAccepted = mayBeAccepted && new.count < keyChanges.count
            mayBeAccepted = false
            if !new.isEmpty || !keyChanges.isEmpty { keyChanges = new }
            if wasAccepted { start() }
        }
        onRefresh()
    }

    private func show(_ new: Outbox?) {
        if new != outbox { outbox = new }
        app.notes?.mailbox.waiting = waiting
        // One that is tried again and comes back is news.
        let seen = seenReturned.intersection(waiting.filter(Self.needsUser).map(\.id))
        if seen != seenReturned { seenReturned = seen }
    }

    // MARK: Deciding when

    private func canExchange(for trigger: RateLimit.Trigger?) -> Bool {
        guard let session = account.session, session != deadSession, app.vault != nil else { return false }
        return !account.isWorking && !isRemovingMac && rateLimit.allows(trigger)
    }

    /// `trigger` is what this can cut a rate limit short for.
    private func start(_ trigger: RateLimit.Trigger? = nil) {
        if task != nil {
            isNextWanted = true
            return
        }
        guard canExchange(for: trigger) else { return }
        rateLimit.willTry(trigger)
        task = Task { [weak self] in await self?.run() }
    }

    private func run() async {
        repeat {
            isNextWanted = false
            cancelRetry()
            await exchangeOnce()
        } while isNextWanted && canExchange(for: nil)
        isNextWanted = false
        task = nil
    }

    private func exchangeOnce() async {
        // What the user has just done shows before the server's answer changes it.
        await reading?.value
        guard let current = currentLetters() else { return }
        let observer = VaultObserver { [weak self] in
            self?.hasNewLetters = true
            self?.refresh()
        }
        // Nil if it was abandoned.
        let report: LettersReport? = await withCheckedContinuation { continuation in
            var waiting: CheckedContinuation<LettersReport?, Never>? = continuation
            func finish(_ report: LettersReport?) {
                waiting?.resume(returning: report)
                waiting = nil
            }
            running = Running(session: current.session) {
                observer.stop()
                finish(nil)
            }
            Task { finish(await current.letters.exchange(observer: observer)) }
        }
        running = nil
        observer.takeIn()
        // If the account or the key has changed meanwhile, this says nothing about them.
        guard let report, isUpToDate(current) else {
            isNextWanted = true
            return
        }
        take(report)
        await refresh().value
        guard isUpToDate(current) else {
            isNextWanted = true
            return
        }
        // If the outbox can't be read, nobody knows when to try its letters again.
        waitForNextTry(after: report.error ?? outboxFailure, session: current.session)
    }

    private func take(_ report: LettersReport) {
        problem = report.error
        // One that stopped early may not have come to this.
        if report.error == nil || left == nil { left = report }
        malformed += Int(report.malformed)
        if !report.addedMacs.isEmpty {
            keep(addedMacs: Array(Set(addedMacs + report.addedMacs.map(Int.init))).sorted())
        }
    }

    private func waitForNextTry(after error: LettersError?, session: AccountSession) {
        var delay = nextTry()
        switch error {
        case .Offline, .Unavailable, .UnexpectedAnswer, .Stopped, .Vault:
            let wait = min(SyncModel.firstRetryDelay * pow(2, Double(failures)), SyncModel.longestRetryDelay)
            delay = min(delay ?? .infinity, wait * Double.random(in: jitter))
            failures += 1
        case .RateLimited(let seconds):
            rateLimit.begin(seconds: seconds)
            delay = (Double(seconds) + 1) * Double.random(in: jitter)
        case .SignedOut:
            deadSession = session
            delay = nil
        case .NeedsPassword, .TooManyMacs:
            // Only the user can do something about it.
            delay = nil
        default:
            failures = 0
        }
        guard let delay else { return }
        retryTimer = scheduler.schedule(after: .seconds(delay)) { [weak self] in
            self?.cancelRetry()
            self?.start()
        }
    }

    /// How many seconds until the first letter that has to wait can be tried again.
    private func nextTry() -> Double? {
        let times = waiting.compactMap { letter -> Date? in
            switch letter.status {
            case .tooManyTries(let until), .mailboxFull(let until): until
            default: nil
            }
        }
        // The core counts whole seconds.
        return times.min().map { max($0.timeIntervalSince(now()), 0) + 1 }
    }

    private func cancelRetry() {
        retryTimer?.cancel()
        retryTimer = nil
        rateLimit.end()
    }

    private static func addedMacsKey(_ session: AccountSession) -> String { "addedMacs.\(session.accountId)" }

    private func keep(addedMacs numbers: [Int]) {
        addedMacs = numbers
        guard let session = account.session else { return }
        if numbers.isEmpty {
            defaults.removeObject(forKey: Self.addedMacsKey(session))
        } else {
            defaults.set(numbers, forKey: Self.addedMacsKey(session))
        }
    }
}
