import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Synchronization
import Testing

/// When letters are exchanged and what the app says about them, with a stand-in for the core.
@MainActor
@Suite struct LettersModelTests {
    private let mac: TestMac
    private let scheduler = ManualScheduler()
    private var mail: FakeLetters { mac.mail }
    private var letters: LettersModel { mac.letters }
    private var account: AccountModel { mac.flow.account }
    private var exchanges: Int { mail.exchanges.withLock { $0 } }

    init() throws {
        mac = try TestMac()
        mac.scheduler = scheduler
    }

    /// The app has opened on a Mac that is signed in, and the first exchange is done.
    private func launch(_ report: LettersReport = lettersReport()) async throws {
        mac.store.session = session("token")
        answer(report)
        _ = letters
        try await account.restore()
        try await idle()
        #expect(exchanges == 1)
    }

    private func answer(_ report: LettersReport) { mail.onExchange = { _, _ in report } }
    private func idle() async throws { try await mac.wait { letters.isIdle } }

    private func advance(_ time: Duration) async throws {
        scheduler.advance(by: time)
        try await idle()
    }

    // MARK: Addresses in letters

    private var checks: Int { mail.checks.withLock { $0 } }

    @Test func addressesAreCheckedAfterAnExchange() async throws {
        var shown = 0
        mail.onCheck = { observer in
            observer.vaultChanged(changes: VaultChanges(contacts: true))
            return nil
        }
        try await launch()
        #expect(checks == 1)
        mac.app.notes?.onChange = { shown += 1 }
        letters.lettersMayHaveArrived()
        try await idle()
        #expect(checks == 2 && shown == 1, "The user's other Macs get it, too.")

        // Without an answer from the server there is nothing to check, and it wouldn't work.
        for error in [LettersError.Offline(message: ""), .NeedsPassword, .RateLimited(retryAfterSeconds: 9), .SignedOut] {
            answer(lettersReport(error))
            letters.macDidWake()
            try await idle()
        }
        #expect(checks == 2)
    }

    /// Letters come and go while a check hangs, and it is never two at a time.
    @Test func nothingWaitsForACheck() async throws {
        let gate = Gate()
        mail.onCheck = { _ in
            await gate.wait()
            return nil
        }
        mac.store.session = session("token")
        _ = letters
        try await account.restore()
        try await mac.wait { checks == 1 && !letters.isExchanging }
        for count in 2...4 {
            letters.lettersMayHaveArrived()
            try await mac.wait { exchanges == count && !letters.isExchanging }
        }
        _ = try letters.write(to: .contact(id: UUID()), title: "Hello", body: "Hello")
        try await mac.wait { exchanges == 5 && !letters.isExchanging && letters.waiting.isEmpty }
        #expect(checks == 1)
        gate.open()
        try await idle()
        #expect(checks == 2)
    }

    /// The connection may be dead after that, and the answer never come.
    @Test func wakingUpEndsACheckThatHangs() async throws {
        let gate = Gate()
        mail.onCheck = { _ in
            await gate.wait()
            return nil
        }
        mac.store.session = session("token")
        _ = letters
        try await account.restore()
        try await mac.wait { checks == 1 && !letters.isExchanging }
        mail.onCheck = { _ in nil }
        letters.macDidWake()
        try await idle()
        #expect(checks == 2 && exchanges == 2)
        gate.open()
    }

    @Test func addressesThatHaveToWaitAreCheckedLater() async throws {
        mail.onCheck = { _ in 3600 }
        try await launch()
        try await advance(.seconds(3600))
        #expect(checks == 1)
        mail.onCheck = { _ in nil }
        try await advance(.seconds(1))
        #expect(checks == 2 && exchanges == 1)
        try await advance(.seconds(7200))
        #expect(checks == 2)
    }

    @Test(arguments: SessionEnd.allCases)
    func aCheckEndsWithTheSession(end: SessionEnd) async throws {
        mac.client.vaultKey = try #require(try? mac.app.vaultKey())
        mac.store.session = session("token")
        try await account.restore()
        try await account.turnOnLock(password: "password")
        let gate = Gate(), stopped = Mutex(false)
        mail.onCheck = { observer in
            await gate.wait()
            stopped.withLock { $0 = $0 || observer.shouldStop() }
            return 60
        }
        _ = letters
        letters.macDidWake()
        try await mac.wait { checks == 1 }
        mail.onCheck = { _ in nil }
        try await end.happen(on: mac)
        gate.open()
        try await mac.wait { stopped.withLock { $0 } }
        try await idle()
        let count = checks
        #expect(count == (end == .otherAccount ? 2 : 1))
        try await advance(.seconds(61))
        #expect(checks == count)
    }

    // MARK: When

    @Test func withoutAnAccountNothingHappens() async throws {
        _ = letters
        try await account.restore()
        letters.macDidWake()
        letters.networkDidChange(isOnline: false)
        letters.networkDidChange(isOnline: true)
        try await advance(.seconds(3600))
        #expect(exchanges == 0)
        #expect(letters.notices(for: .inbox) == [.noAccount])
        #expect(!letters.needsPassword)
        #expect(throws: LettersError.SignedOut) { try letters.write(to: .contact(id: UUID()), title: "", body: "") }
    }

    @Test func liveNewsTheNetworkAndWakingUp() async throws {
        let live = FakeLive()
        mac.connect = { _ in live }
        try await launch()
        live.send(.lookForNews(records: false, letters: true))
        try await mac.wait { exchanges == 2 }
        live.send(.lookForNews(records: true, letters: false))
        try await mac.wait { mac.client.syncs.withLock { $0 } == 2 }
        try await idle()
        #expect(exchanges == 2)
        letters.macDidWake()
        try await idle()
        letters.networkDidChange(isOnline: true)
        letters.networkDidChange(isOnline: false)
        try await idle()
        #expect(exchanges == 3)
        letters.networkDidChange(isOnline: true)
        try await idle()
        #expect(exchanges == 4)
    }

    @Test func onlyOneExchangeAtATime() async throws {
        let running = Mutex(0), most = Mutex(0), gate = Gate()
        mail.onExchange = { _, _ in
            let now = running.withLock { $0 += 1; return $0 }
            most.withLock { $0 = max($0, now) }
            await gate.wait()
            running.withLock { $0 -= 1 }
            return lettersReport()
        }
        mac.store.session = session("token")
        _ = letters
        try await account.restore()
        try await mac.wait { exchanges == 1 }
        for _ in 0..<5 {
            mac.sync.onLetters()
            letters.retry(UUID())
            letters.networkDidChange(isOnline: true)
        }
        gate.open()
        try await idle()
        // All of them together get one more.
        #expect(exchanges == 2)
        #expect(most.withLock { $0 } == 1)
    }

    /// The Mac slept, and the answer will never come.
    @Test(arguments: [true, false])
    func aDeadConnectionHoldsNothingUp(afterSleep: Bool) async throws {
        let made = Mutex(0)
        mac.makeLetters = { [mail] _, _ in
            made.withLock { $0 += 1 }
            return mail
        }
        try await launch()
        let gate = Gate(), wasStopped = Mutex<Bool?>(nil), isFirst = Mutex(true), before = made.withLock { $0 }
        mail.onExchange = { _, observer in
            guard isFirst.withLock({ first in defer { first = false }; return first }) else { return lettersReport() }
            await gate.wait()
            wasStopped.withLock { $0 = observer.shouldStop() }
            return lettersReport(.SignedOut)
        }
        mac.sync.onLetters()
        try await mac.wait { exchanges == 2 }
        if afterSleep {
            letters.macDidWake()
        } else {
            letters.networkDidChange(isOnline: false)
            letters.networkDidChange(isOnline: true)
        }
        try await idle()
        #expect(exchanges == 3 && letters.problem == nil)
        #expect(made.withLock { $0 } == before + 1)
        gate.open()
        try await mac.wait { wasStopped.withLock { $0 } != nil }
        #expect(wasStopped.withLock { $0 } == true)
        letters.macDidWake()
        try await idle()
        #expect(exchanges == 4 && letters.problem == nil)
    }

    @Test(arguments: SessionEnd.allCases, [nil, .RateLimited(retryAfterSeconds: 60), .SignedOut] as [LettersError?])
    func aLateAnswerDoesNothing(ending: SessionEnd, late: LettersError?) async throws {
        _ = letters
        try await account.signIn(name: "Ada", address: "address", password: "password")
        try await account.turnOnLock(password: "password")
        try await idle()
        let gate = Gate(), wasStopped = Mutex<Bool?>(nil), before = exchanges
        mail.onExchange = { _, observer in
            await gate.wait()
            wasStopped.withLock { $0 = observer.shouldStop() }
            return lettersReport(late, addedMacs: [2], unverified: 1, malformed: 1)
        }
        mac.sync.onLetters()
        try await mac.wait { exchanges == before + 1 }
        answer(lettersReport())
        try await ending.happen(on: mac)
        try await idle()
        let after = exchanges
        gate.open()
        try await mac.wait { wasStopped.withLock { $0 } != nil }
        #expect(wasStopped.withLock { $0 } == true)
        try await advance(.seconds(3600))
        #expect(exchanges == after && letters.problem == nil)
        #expect(letters.notices(for: .inbox) == (ending == .otherAccount ? [] : [.noAccount]))
        // Nothing keeps the next one from starting.
        if ending == .lock { #expect(await mac.unlock(password: "password") == nil) }
        mac.sync.onLetters()
        try await idle()
        #expect((exchanges > after) == (ending != .signOut))
        #expect(letters.notices(for: .inbox) == (ending == .signOut ? [.noAccount] : []))
    }

    @Test func errorsAreTriedAgainMoreAndMoreSlowly() async throws {
        try await launch(lettersReport(.Offline(message: "")))
        try await advance(.seconds(4))
        #expect(exchanges == 1)
        try await advance(.seconds(1))
        #expect(exchanges == 2)
        try await advance(.seconds(9))
        #expect(exchanges == 2)
        try await advance(.seconds(1))
        #expect(exchanges == 3)
        // Still online, as far as the Mac knows, but this may have helped.
        letters.networkDidChange(isOnline: true)
        try await idle()
        #expect(exchanges == 4)
    }

    /// Many Macs mustn't all come back at once.
    @Test func everyWaitAfterAnErrorIsSpread() async throws {
        mac.jitter = 1.25...1.25
        try await launch(lettersReport(.Offline(message: "")))
        for (count, (error, delay)) in ([
            (.RateLimited(retryAfterSeconds: 60), 6.25),
            // The core counts whole seconds. This is no failure that makes the next wait longer.
            (.Unavailable, 76.25), (.Unavailable, 12.5), (.Unavailable, 25), (.Unavailable, 50), (.Unavailable, 100),
            (.Unavailable, 200), (.Unavailable, 375), (nil, 375),
        ] as [(LettersError?, Double)]).enumerated() {
            answer(lettersReport(error))
            try await advance(.seconds(delay) - .milliseconds(1))
            #expect(exchanges == count + 1)
            try await advance(.milliseconds(1))
            #expect(exchanges == count + 2)
        }
        try await advance(.seconds(3600))
        #expect(exchanges == 10)
        // After a success it starts from the beginning.
        answer(lettersReport(.Offline(message: "")))
        letters.macDidWake()
        try await idle()
        try await advance(.seconds(6.25))
        #expect(exchanges == 12)
    }

    @Test func anotherAccountStartsFromTheBeginning() async throws {
        try await launch(lettersReport(.Offline(message: "")))
        try await advance(.seconds(5))
        #expect(exchanges == 2)
        try await account.signOut()
        try await account.signIn(name: "Ada", address: "address", password: "password")
        try await idle()
        let before = exchanges
        try await advance(.seconds(5))
        #expect(exchanges == before + 1)
    }

    @Test func whatAskedBeforeARateLimitWaitsToo() async throws {
        try await launch()
        let gate = Gate()
        mail.onExchange = { _, _ in
            await gate.wait()
            return lettersReport(.RateLimited(retryAfterSeconds: .max))
        }
        mac.sync.onLetters()
        try await mac.wait { exchanges == 2 }
        letters.retry(UUID())
        gate.open()
        try await idle()
        #expect(exchanges == 2)
    }

    @Test func aRateLimitIsKept() async throws {
        try await launch(lettersReport(.RateLimited(retryAfterSeconds: 60)))
        letters.macDidWake()
        letters.networkDidChange(isOnline: false)
        letters.networkDidChange(isOnline: true)
        try await advance(.seconds(59))
        #expect(exchanges == 1)
        answer(lettersReport())
        try await advance(.seconds(2))
        #expect(exchanges == 2)
    }

    /// This once ended the app at every launch, so the test runs in a process of its own.
    @Test func theLongestRateLimitDoesNotEndTheApp() async {
        await #expect(processExitsWith: .success) {
            try await MainActor.run { try LettersModelTests() }.launch(lettersReport(.RateLimited(retryAfterSeconds: .max)))
        }
    }

    @Test(arguments: [301, 86400, .max] as [UInt32])
    func aLongRateLimitCanBeCutShort(seconds: UInt32) async throws {
        let live = FakeLive()
        mac.connect = { _ in live }
        try await launch(lettersReport(.RateLimited(retryAfterSeconds: seconds)))
        live.send(.lookForNews(records: false, letters: true))
        for _ in 1...5 {
            letters.networkDidChange(isOnline: false)
            letters.networkDidChange(isOnline: true)
            letters.macDidWake()
            try await idle()
            try await advance(.seconds(20))
        }
        #expect(exchanges == 2)
        // The user doesn't have to wait for the next time. But many clicks are still one try.
        for _ in 1...5 {
            letters.retry(UUID())
            try await idle()
        }
        #expect(exchanges == 3)
        try await advance(.seconds(300))
        answer(lettersReport())
        letters.macDidWake()
        try await idle()
        #expect(exchanges == 4)
        #expect(letters.problem == nil)
    }

    @Test func aLetterThatHasToWaitIsTriedAgainInTime() async throws {
        let start = Date.now
        mac.now = { [scheduler] in start.addingTimeInterval(scheduler.now / .seconds(1)) }
        // That is a time for this Mac only, so it isn't spread.
        mac.jitter = 1.25...1.25
        mail.waiting = [waitingLetter(status: .tooManyTries(until: start.addingTimeInterval(600)))]
        try await launch()
        try await advance(.seconds(600))
        #expect(exchanges == 1)
        // An error doesn't put it off, and may bring an earlier try.
        mail.waiting[0].status = .tooManyTries(until: start.addingTimeInterval(603))
        answer(lettersReport(.Offline(message: "")))
        try await advance(.seconds(1))
        #expect(exchanges == 2)
        try await advance(.seconds(3))
        #expect(exchanges == 3)
        mail.waiting[0].status = .tooManyTries(until: start.addingTimeInterval(6000))
        try await advance(.seconds(1))
        #expect(exchanges == 4)
        try await advance(.seconds(25))
        #expect(exchanges == 5)
    }

    @Test func aDeadSessionIsLeftAloneUntilTheUserSignsIn() async throws {
        try await launch(lettersReport(.SignedOut))
        letters.macDidWake()
        try await advance(.seconds(3600))
        #expect(exchanges == 1)
        #expect(letters.notices(for: .sent) == [.signedOut])
        answer(lettersReport())
        try await account.signIn(name: "Ada", address: "address", password: "password")
        try await mac.wait { exchanges > 1 }
        try await idle()
        #expect(letters.problem == nil)
    }

    /// Otherwise its letters would go to the other account.
    @Test func anExchangeStopsBeforeTheVaultGetsAnotherKey() async throws {
        try await launch()
        let gate = Gate(), observers = Mutex<[any SyncObserver]>([])
        mail.onExchange = { _, observer in
            observers.withLock { $0.append(observer) }
            await gate.wait()
            return lettersReport(.TooManyMacs)
        }
        letters.macDidWake()
        try await mac.wait { observers.withLock { $0.count } == 1 }
        mac.client.accountID = "other"
        var wasStopped: Bool?
        mac.client.duringSignIn = { #expect(observers.withLock { !$0[0].shouldStop() }) }
        let onChange = account.onChange
        account.onChange = {
            onChange()
            if account.session == nil, wasStopped == nil { wasStopped = observers.withLock { $0[0].shouldStop() } }
        }
        try await account.signIn(name: "Ben", address: "address", password: "password")
        #expect(wasStopped == true)
        #expect(mac.keys.key == accountKey)
        gate.open()
        try await idle()
    }

    @Test func whatOneAccountHadIsGoneForTheNext() async throws {
        mail.changes = [FakeKeyChange(name: "Ben")]
        mail.waiting = [waitingLetter()]
        try await launch(lettersReport(addedMacs: [2]))
        #expect(letters.notices(for: .inbox) == [.addedMacs([2]), .keyChanged(name: "Ben", index: 0)])
        mac.app.notes?.selectSidebar(.sent)
        #expect(mac.app.notes?.mailbox.rows.count == 1)
        try await account.signOut()
        #expect(letters.waiting.isEmpty)
        #expect(mac.app.notes?.mailbox.rows.isEmpty == true)
        #expect(letters.notices(for: .inbox) == [.noAccount])
    }

    @Test func nothingIsExchangedWhileTheNotesAreLocked() async throws {
        _ = letters
        try await account.signIn(name: "Ada", address: "address", password: "password")
        try await account.turnOnLock(password: "password")
        try await idle()
        mail.changes = [FakeKeyChange(name: "Ben")]
        let gate = Gate(), observers = Mutex<[any SyncObserver]>([])
        mail.onExchange = { _, observer in
            observers.withLock { $0.append(observer) }
            await gate.wait()
            return lettersReport(.Vault(message: "closed"))
        }
        letters.macDidWake()
        try await mac.wait { observers.withLock { $0.count } == 1 }
        let waiting = try letters.write(to: .person(name: "Ben", address: "address"), title: "Hello", body: "# Hello")
        letters.sheet = .macs

        // In the middle of an exchange.
        try account.lockNow()
        #expect(observers.withLock { $0[0].shouldStop() })
        #expect(letters.waiting.isEmpty && letters.keyChanges.isEmpty && letters.macs.isEmpty)
        #expect(letters.sheet == nil)
        #expect(letters.unreadCount == 0)
        gate.open()
        try await idle()
        let before = exchanges
        letters.macDidWake()
        letters.networkDidChange(isOnline: false)
        letters.networkDidChange(isOnline: true)
        try await advance(.seconds(3600))
        #expect(exchanges == before)
        #expect(letters.problem == nil)

        mail.onExchange = { _, _ in lettersReport() }
        #expect(await mac.unlock(password: "password") == nil)
        try await idle()
        #expect(letters.waiting.map(\.id) == [waiting])
        #expect(exchanges == before + 1)
    }

    /// The first look at the outbox takes so long that everything asks for an exchange meanwhile.
    @Test func aSlowLookAtTheOutboxStartsNothingTwice() async throws {
        let slow = SlowAnswer()
        mail.onRead = { slow.wait() }
        mac.store.session = session("token")
        _ = letters
        try await account.restore()
        try await mac.wait { slow.isAwaited }
        letters.macDidWake()
        mac.sync.onLetters()
        #expect(exchanges == 0)
        slow.answer()
        try await idle()
        #expect(exchanges == 1)
    }

    /// The same while the account changes. Nothing may start before that is done.
    @Test func aSlowLookAtTheOutboxStartsNothingWhileTheAccountChanges() async throws {
        try await launch()
        let slowOutbox = SlowAnswer(), slowKeychain = SlowAnswer()
        mail.onRead = { slowOutbox.wait() }
        letters.retry(UUID())
        try await mac.wait { slowOutbox.isAwaited }
        try await account.signOut()
        mac.client.accountID = "other"
        mac.store.slowAnswer = slowKeychain
        async let signedIn: Void = account.signIn(name: "Ben", address: "address", password: "password")
        try await mac.wait { slowKeychain.isAwaited }
        let reads = mail.reads.withLock { $0 }
        slowOutbox.answer()
        try await mac.wait { mail.reads.withLock { $0 } > reads && letters.isIdle }
        #expect(exchanges == 1)
        slowKeychain.answer()
        try await signedIn
        try await idle()
        #expect(exchanges == 2)
    }

    // MARK: Passwords and Macs

    @Test func turningOnLetters() async throws {
        mail.list = []
        try await launch(lettersReport(.NeedsPassword))
        #expect(letters.needsPassword)
        #expect(letters.sheet == nil)
        try await advance(.seconds(3600))
        #expect(exchanges == 1)
        mail.passwordError = .WrongPassword
        await #expect(throws: LettersError.WrongPassword) { try await letters.turnOn(password: "wrong") }
        mail.passwordError = nil
        await #expect(throws: LettersError.NeedsPassword) { try await letters.turnOn(password: "right") }
        mail.onExchange = { letters, _ in
            letters.list = [MacWithLetters(number: 1, isThisMac: true)]
            return lettersReport()
        }
        try await letters.turnOn(password: "right")
        #expect(letters.isTurnedOn && !letters.needsPassword)
        #expect(letters.notices(for: .inbox).isEmpty)
    }

    @Test func aNewMacIsShownUntilTheUserHasSeenIt() async throws {
        try await launch(lettersReport(addedMacs: [3, 2]))
        answer(lettersReport())
        letters.macDidWake()
        try await idle()
        #expect(letters.notices(for: .inbox) == [.addedMacs([2, 3])])
        #expect(letters.notices(for: .sent) == [.addedMacs([2, 3])])
        // After a relaunch.
        let next = LettersModel(app: mac.app, account: account, make: { [mail] _, _ in mail }, scheduler: scheduler, defaults: mac.defaults)
        next.accountDidChange()
        #expect(next.notices(for: .inbox) == [.addedMacs([2, 3])])
        try await letters.removeMac(3, password: "password")
        #expect(mail.removed == [3])
        #expect(letters.notices(for: .inbox) == [.addedMacs([2])])
        letters.dismissAddedMacs()
        #expect(letters.notices(for: .inbox).isEmpty)
    }

    @Test func signingOutCanTurnOffLetters() async throws {
        try await launch()
        let flow = mac.flow
        flow.open(.signOut)
        flow.turnsOffLetters = true
        flow.submit()
        #expect(flow.failedField == .password)
        mail.passwordError = .WrongPassword
        flow.password = "wrong"
        flow.submit()
        await mac.waitUntilIdle()
        #expect(flow.failure == "The password is wrong.")
        #expect(flow.failedField == .password)
        mail.passwordError = .Offline(message: "")
        flow.submit()
        await mac.waitUntilIdle()
        #expect(flow.failure?.contains("still signed in") == true)
        #expect(letters.hasAccount)
        mail.passwordError = nil
        // The failed attempts are followed by an exchange.
        try await mac.wait { letters.isIdle }
        let before = exchanges
        flow.submit()
        await mac.waitUntilIdle()
        #expect(flow.screen == .done(.signedOut))
        #expect(mail.removed == [1])
        #expect(!letters.hasAccount)
        // Nothing may turn them on again.
        #expect(exchanges == before)
        #expect(!flow.turnsOffLetters)
    }

    /// Letters go first, then the lock, and then the session.
    @Test func signingOutWithLettersAndTheLock() async throws {
        mac.store.session = session("token")
        let key = try #require(mac.keys.key)
        mac.client.vaultKey = key
        _ = letters
        try await account.restore()
        try await idle()
        try await account.turnOnLock(password: "password")
        try await idle()
        let flow = mac.flow
        flow.open(.signOut)
        flow.turnsOffLetters = true
        flow.password = "password"
        mail.passwordError = .Offline(message: "")
        flow.submit()
        await mac.waitUntilIdle()
        #expect(account.isLockOn && account.signedInName == "Ada")
        #expect(letters.isTurnedOn)

        // Letters are off, but the lock isn't.
        mail.passwordError = nil
        mac.keys.isDenied = true
        flow.submit()
        await mac.waitUntilIdle()
        #expect(mail.removed == [1])
        #expect(flow.failure?.contains("the lock is still on") == true)
        #expect(account.isLockOn && account.signedInName == "Ada")
        #expect(!letters.isTurnedOn)

        // What is left needs neither the password nor a connection.
        mail.passwordError = .Offline(message: "")
        mac.keys.isDenied = false
        flow.submit()
        await mac.waitUntilIdle()
        #expect(flow.screen == .done(.signedOut) && flow.failure == nil)
        #expect(account.isLockOff && mac.keys.key == key)
        #expect(mac.store.account == nil)
    }

    // MARK: What it says

    @Test func acceptingAKeySendsWhatWaited() async throws {
        let change = FakeKeyChange(name: "Ben")
        mail.changes = [change]
        mail.waiting = [waitingLetter(status: .keyChanged)]
        try await launch()
        #expect(letters.status(of: letters.waiting[0]).contains("The key of “Ben” has changed"))
        #expect(letters.waiting.count == 1)
        mail.onExchange = { letters, _ in
            letters.waiting = []
            return lettersReport()
        }
        try letters.accept(change)
        try await idle()
        #expect(letters.keyChanges.isEmpty && letters.waiting.isEmpty)
        #expect(throws: LettersError.NotFound) { try letters.accept(change) }
    }

    @Test func aKeyThatAnotherMacAcceptedStartsAnExchange() async throws {
        mail.changes = [FakeKeyChange(name: "Ben")]
        try await launch()
        mac.app.notes?.takeInSyncedChanges()
        try await idle()
        #expect(exchanges == 1)
        mail.changes = []
        mac.app.notes?.takeInSyncedChanges()
        try await idle()
        #expect(exchanges == 2)
    }

    @Test func everyStatusSaysWhatHappensNext() async throws {
        try await launch(lettersReport(.Offline(message: "")))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/London"))
        let now = try Date("2026-03-10T22:00:00Z", strategy: .iso8601)
        let dates = NoteDates(now: now, calendar: calendar, locale: Locale(identifier: "en_GB"))
        func status(_ status: LetterStatus) -> String { letters.status(of: waitingLetter(status: status), dates: dates) }
        #expect(status(.tooManyTries(until: now.addingTimeInterval(1800))) == "Not sent yet, because you’ve reached a limit for sending letters. Rolltop tries again at 22:30.")
        #expect(status(.mailboxFull(until: now.addingTimeInterval(3 * 3600))).hasSuffix("tries again tomorrow at 01:00."))
        #expect(status(.tooManyTries(until: now)).hasSuffix("tries again in a moment."))
        #expect(status(.noSuchPerson).contains("Nobody has this name and address"))
        #expect(status(.waiting).contains("when you’re online"))
    }

    @Test func lettersThatCannotBeShownAreCounted() async throws {
        try await launch(lettersReport(unverified: 2, tooOld: 3, malformed: 1))
        #expect(letters.notices(for: .inbox) == [.unverified(2), .tooOld(3), .malformed(1)])
        #expect(letters.notices(for: .sent).isEmpty)
        letters.dismissMalformed()
        #expect(letters.notices(for: .inbox) == [.unverified(2), .tooOld(3)])
    }
}
