import Foundation
import Observation
import RolltopCore
import Synchronization

/// Decides when to sync, and says how it's going. The Rust core does the syncing.
///
/// Only one sync runs at a time. What asks for another one meanwhile gets it afterwards.
/// One that has to end at once is abandoned: it can't use the vault any more.
/// After an error, Rolltop waits longer each time before it tries again by itself.
///
/// Without an account this never does anything, and `state` is nil.
@MainActor
@Observable
public final class SyncModel {
    /// How long the user must have stopped typing before the changes are sent.
    static let editDelay: Duration = .seconds(3)
    /// The longest that changes wait while typing doesn't stop.
    static let editDeadline: Duration = .seconds(30)
    /// The longest that quitting may wait for the last changes.
    public static let quitLimit: Duration = .milliseconds(1500)
    /// How long to wait after the first error. This doubles with each one that follows.
    static let firstRetryDelay = 5.0
    static let longestRetryDelay = 300.0
    /// How long to wait while the server is full.
    static let fullServerDelay = 3600.0

    /// What a sync is for. A later one may cut a longer wait short.
    private enum Trigger: Int, Comparable {
        case edit
        /// Another Mac changed something. So the server can be reached.
        case serverChange
        /// The Mac says that now is a good time.
        case resume
        /// The user does.
        case user

        static func < (a: Trigger, b: Trigger) -> Bool { a.rawValue < b.rawValue }
    }

    /// Why the next try has to wait for `retryTimer`.
    private enum Wait {
        case offline
        case trouble
        /// The server has said how long. `rateLimit` knows more.
        case rateLimit
    }

    private struct Running {
        let session: AccountSession
        /// Stops the sync and goes on without waiting for it. All it can still do is wait
        /// for an answer, which may take minutes if the connection is dead.
        let abandon: () -> Void
    }

    /// How the last sync ended. Nil before that, and after the user asked for another.
    private var outcome: SyncState?
    private var task: Task<Void, Never>?
    /// Whether the user changed something that the server doesn't have yet.
    private var hasUnsentChanges = false

    @ObservationIgnored private var changeCount = 0
    /// Another sync to do after the running one.
    @ObservationIgnored private var next: Trigger?
    /// The connection on which the server says that something has changed.
    @ObservationIgnored private var live: (session: AccountSession, connection: any LiveConnectionProtocol)?
    @ObservationIgnored private var running: Running?
    @ObservationIgnored private var editTimer: (any ScheduledAction)?
    @ObservationIgnored private var deadlineTimer: (any ScheduledAction)?
    @ObservationIgnored private var retryTimer: (any ScheduledAction)?
    @ObservationIgnored private var wait: Wait?
    @ObservationIgnored private let rateLimit: RateLimit
    @ObservationIgnored private var failures = 0
    /// The user has to sign in again before this session is of any use.
    @ObservationIgnored private var deadSession: AccountSession?
    @ObservationIgnored private var wasOnline = true

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let account: AccountModel
    @ObservationIgnored private let client: any AccountClientProtocol
    @ObservationIgnored private let connect: (AccountSession) -> (any LiveConnectionProtocol)?
    @ObservationIgnored private let scheduler: any Scheduler
    /// Spreads out the tries of many Macs after the server had a problem.
    @ObservationIgnored private let jitter: ClosedRange<Double>

    /// Called when letters may be waiting on the server.
    @ObservationIgnored var onLetters: () -> Void = {}

    /// Make this before the account is restored. It then starts by itself. `connect` opens
    /// a live connection.
    public init(
        app: AppModel,
        account: AccountModel,
        client: any AccountClientProtocol,
        connect: @escaping (AccountSession) -> (any LiveConnectionProtocol)?,
        scheduler: any Scheduler = TaskScheduler(),
        jitter: ClosedRange<Double> = 1...1.25
    ) {
        self.app = app
        self.account = account
        self.client = client
        self.connect = connect
        self.scheduler = scheduler
        rateLimit = RateLimit(scheduler: scheduler)
        self.jitter = jitter
        app.onOpen = { [weak self] in self?.notesDidOpen() }
        account.onChange = { [weak self] in self?.accountDidChange() }
        if app.notes != nil { notesDidOpen() }
    }

    /// Nil without an account, or without open notes.
    public var state: SyncState? {
        guard account.session != nil, app.notes != nil else { return nil }
        switch outcome {
        case nil: return .syncing
        case .synced?: return task != nil || hasUnsentChanges ? .syncing : .synced
        // A new try doesn't change what's shown until it works.
        case let outcome?: return outcome
        }
    }

    /// Whether a sync is running, for tests.
    var isRunning: Bool { task != nil }

    /// How many changes the server doesn't have. This reads the vault.
    public func waitingChanges() -> Int {
        guard let session = account.session,
              let status = try? app.vault?.syncStatus(accountId: session.accountId)
        else { return 0 }
        return Int(status.waiting)
    }

    /// Opens a note that a `SyncProblem` is about.
    public func showNote(_ id: UUID) { app.notes?.openNote(id) }

    // MARK: When to sync

    /// Something in the account may have changed. This can be called at any time and as
    /// often as you like.
    func serverDidChange() {
        start(.serverChange)
    }

    /// For the user's Sync Now command.
    public func syncNow() {
        guard rateLimit.allows(.user), deadSession == nil || deadSession != account.session else { return }
        outcome = nil
        failures = 0
        start(.user)
    }

    public func macDidWake() {
        live?.connection.checkNow()
        // Its connection is most likely dead. Sending the same again does no harm.
        running?.abandon()
        start(.resume)
    }

    /// Call this with every change of the Mac's network.
    public func networkDidChange(isOnline: Bool) {
        let isBack = isOnline && !wasOnline
        wasOnline = isOnline
        guard isBack || isOnline && wait == .offline else { return }
        live?.connection.checkNow()
        if isBack { running?.abandon() }
        start(.resume)
    }

    private func notesDidOpen() {
        app.notes?.onChange = { [weak self] in self?.notesDidChange() }
        updateLiveConnection()
        start(.resume)
    }

    private func accountDidChange() {
        defer { updateLiveConnection() }
        if let running, running.session != account.session { running.abandon() }
        if account.session == nil {
            cancelEditTimers()
            cancelRetry()
            outcome = nil
            hasUnsentChanges = false
            return
        }
        if deadSession != nil, deadSession != account.session {
            deadSession = nil
            outcome = nil
        }
        if !account.isWorking { start(.resume) }
    }

    private func notesDidChange() {
        guard account.session != nil else { return }
        changeCount += 1
        if !hasUnsentChanges { hasUnsentChanges = true }
        editTimer?.cancel()
        editTimer = scheduler.schedule(after: Self.editDelay) { [weak self] in self?.start(.edit) }
        if deadlineTimer == nil {
            deadlineTimer = scheduler.schedule(after: Self.editDeadline) { [weak self] in self?.start(.edit) }
        }
    }

    // MARK: Live updates

    /// Opens the connection while there is a session to use it with, and closes it
    /// otherwise. That includes the time while the account is changing, because the server
    /// then ends the session, and that is no news.
    private func updateLiveConnection() {
        let canUse = account.session != deadSession && !account.isWorking && app.vault != nil
        let session = canUse ? account.session : nil
        guard live?.session != session else { return }
        live?.connection.close()
        live = nil
        guard let session, let connection = connect(session) else { return }
        live = (session, connection)
        Task { [weak self] in
            while let update = await connection.next() {
                // Nil if this was closed while the update was on its way.
                guard let self, live?.connection === connection else { return }
                take(update, session: session)
            }
        }
    }

    private func take(_ update: LiveUpdate, session: AccountSession) {
        switch update {
        case .lookForNews(let records, let letters):
            if records { serverDidChange() }
            if letters { onLetters() }
        case .signedOut:
            running?.abandon()
            cancelRetry()
            handle(SyncError.SignedOut, session: session)
        }
    }

    // MARK: Quitting

    /// Whether there are changes that the server could still get before the app quits.
    public var hasWorkBeforeQuitting: Bool { hasUnsentChanges && canSync(for: .edit) }

    /// Sends the last changes. Gives up after a moment: the next launch sends them too.
    public func finishBeforeQuitting() async {
        guard hasWorkBeforeQuitting else { return }
        start(.edit)
        guard let task else { return }
        await withCheckedContinuation { continuation in
            var waiting: CheckedContinuation<Void, Never>? = continuation
            func finish() {
                waiting?.resume()
                waiting = nil
            }
            _ = scheduler.schedule(after: Self.quitLimit) { finish() }
            Task {
                await task.value
                finish()
            }
        }
    }

    // MARK: Syncing

    /// Not while the account is changing, because the notes may be moving to another key.
    /// `accountDidChange` starts a sync after that.
    private func canSync(for trigger: Trigger) -> Bool {
        guard let session = account.session, session != deadSession, !account.isWorking, app.vault != nil else { return false }
        return switch wait {
        case nil: true
        case .offline: trigger > .edit
        case .trouble: trigger >= .resume
        case .rateLimit: rateLimit.allows(Self.early(trigger))
        }
    }

    /// Which of the tries that can cut a rate limit short this is.
    private static func early(_ trigger: Trigger) -> RateLimit.Trigger? {
        switch trigger {
        case .edit, .serverChange: nil
        case .resume: .mac
        case .user: .user
        }
    }

    private func start(_ trigger: Trigger) {
        cancelEditTimers()
        if task != nil {
            next = max(next ?? trigger, trigger)
            return
        }
        guard canSync(for: trigger) else { return }
        rateLimit.willTry(Self.early(trigger))
        task = Task { [weak self] in await self?.run() }
    }

    private func run() async {
        var trigger: Trigger?
        repeat {
            next = nil
            cancelRetry()
            await syncOnce()
            trigger = next
            // What asked for another one did so before the server said to wait.
        } while !rateLimit.isActive && trigger.map(canSync) == true
        next = nil
        task = nil
    }

    private func syncOnce() async {
        guard let session = account.session, let vault = app.vault else { return }
        let changesBefore = changeCount
        let observer = VaultObserver { [weak self] in self?.app.notes?.takeInSyncedChanges() }
        // Nil if it was abandoned.
        let result: Result<SyncReport, SyncError>? = await withCheckedContinuation { continuation in
            var waiting: CheckedContinuation<Result<SyncReport, SyncError>?, Never>? = continuation
            func finish(_ result: Result<SyncReport, SyncError>?) {
                waiting?.resume(returning: result)
                waiting = nil
            }
            running = Running(session: session) {
                observer.stop()
                finish(nil)
            }
            Task { [client] in
                do {
                    finish(.success(try await client.sync(vault: vault, session: session, observer: observer)))
                } catch {
                    finish(.failure(error as? SyncError ?? .UnexpectedAnswer))
                }
            }
        }
        running = nil
        observer.takeIn()
        // If the account or the key has changed meanwhile, this says nothing about them.
        guard let result, session == account.session, session != deadSession, vault === app.vault else {
            next = .resume
            return
        }
        switch result {
        case .success(let report):
            handle(report, hasNewChanges: changeCount != changesBefore)
        case .failure(let error):
            handle(error, session: session)
        }
    }

    private func handle(_ report: SyncReport, hasNewChanges: Bool) {
        if !hasNewChanges { hasUnsentChanges = false }
        let lack = lackOfRoom(in: report)
        // Other Macs were faster several times, for example.
        let isUnfinished = report.status.waiting > 0 && !hasNewChanges
        outcome = problem(in: report).map(SyncState.problem) ?? lack?.state ?? (isUnfinished ? .delayed : .synced)
        if outcome == .delayed { return retryLater(.trouble) }
        failures = 0
        // Until then, a sync still sends what fits. So this doesn't hold up any other.
        if let lack { schedule(after: lack.seconds) }
    }

    /// What to show, and when to try again, if there will be room for the rest later.
    private func lackOfRoom(in report: SyncReport) -> (state: SyncState, seconds: Double)? {
        guard report.isStorageFull, let storage = report.storage else { return nil }
        if storage.serverIsFull { return (.serverFull, Self.fullServerDelay) }
        return storage.limitGrowsInSeconds.map {
            (.partlySynced(used: storage.used, limit: storage.limit), max(Double($0), Self.firstRetryDelay))
        }
    }

    private func problem(in report: SyncReport) -> SyncProblem? {
        if report.isStorageFull, lackOfRoom(in: report) == nil { return .storageFull(limit: report.storage?.limit) }
        if let first = report.status.tooLarge.first {
            return .tooLarge(titles: report.status.tooLarge.map { app.notes?.title(of: $0) ?? app.notes?.mailbox.title(ofDraft: $0) ?? "" }, first: first)
        }
        if report.status.unreadable > 0 { return .unreadable(Int(report.status.unreadable)) }
        return nil
    }

    private func handle(_ error: SyncError, session: AccountSession) {
        switch error {
        case .Offline:
            outcome = .offline
            retryLater(.offline)
        case .SignedOut:
            outcome = .problem(.signedOut)
            deadSession = session
            updateLiveConnection()
        case .WrongKey:
            outcome = .problem(.wrongKey)
            deadSession = session
            updateLiveConnection()
        case .RateLimited(let seconds):
            outcome = .delayed
            rateLimit.begin(seconds: seconds)
            retryLater(.rateLimit, atLeast: Double(seconds))
        case .Unavailable, .UnexpectedAnswer, .Stopped:
            outcome = .delayed
            retryLater(.trouble)
        case .Vault(let message):
            outcome = .problem(.vault(message))
            retryLater(.trouble)
        }
    }

    private func retryLater(_ reason: Wait, atLeast seconds: Double = 0) {
        let delay = min(Self.firstRetryDelay * pow(2, Double(failures)), Self.longestRetryDelay)
        failures += 1
        wait = reason
        schedule(after: max(delay, seconds))
    }

    private func schedule(after seconds: Double) {
        retryTimer = scheduler.schedule(after: .seconds(seconds * Double.random(in: jitter))) { [weak self] in
            self?.cancelRetry()
            self?.start(.resume)
        }
    }

    private func cancelRetry() {
        retryTimer?.cancel()
        retryTimer = nil
        wait = nil
        rateLimit.end()
    }

    private func cancelEditTimers() {
        editTimer?.cancel()
        deadlineTimer?.cancel()
        editTimer = nil
        deadlineTimer = nil
    }
}

/// Follows one sync or one exchange of letters, on its thread.
final class VaultObserver: SyncObserver {
    private struct State {
        var shouldStop = false
        var hasChanges = false
    }

    private let state = Mutex(State())
    private let show: @MainActor () -> Void

    init(show: @escaping @MainActor () -> Void) {
        self.show = show
    }

    func shouldStop() -> Bool { state.withLock(\.shouldStop) }

    func stop() { state.withLock { $0.shouldStop = true } }

    func vaultChanged() {
        let isKnown = state.withLock { state in
            defer { state.hasChanges = true }
            return state.hasChanges
        }
        if !isKnown { Task { @MainActor in takeIn() } }
    }

    /// Shows the changes that aren't shown yet.
    @MainActor
    func takeIn() {
        let hasChanges = state.withLock { state in
            defer { state.hasChanges = false }
            return state.hasChanges
        }
        if hasChanges { show() }
    }
}
