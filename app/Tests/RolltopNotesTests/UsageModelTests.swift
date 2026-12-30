import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

/// Asking the server how much is used, and what the lines in Settings say.
@MainActor
@Suite struct UsageModelTests {
    private let mac: TestMac
    private var model: UsageModel { mac.flow.usage }

    init() throws { mac = try TestMac() }

    private func signIn() async {
        mac.store.session = session("token")
        await mac.flow.restore()
    }

    @Test func nothingWithoutAnAccount() async {
        await model.refresh()
        #expect(model.state == nil)
        #expect(mac.client.usageAsked.isEmpty)
    }

    @Test func theLastNumbersStayWithoutAnAnswer() async {
        await signIn()
        #expect(model.state == .asking)
        await model.refresh()
        #expect(model.state == .known(usage(), trouble: nil))

        for (error, trouble) in [
            (AccountError.Connection(message: ""), UsageModel.Trouble.offline), (.SessionEnded, .sessionEnded),
            (.RateLimited(retryAfterSeconds: 9), .other), (.Unavailable, .other), (.UnexpectedAnswer, .other),
        ] {
            mac.client.error = error
            await model.refresh()
            #expect(model.state == .known(usage(), trouble: trouble))
        }
        mac.client.error = nil
        mac.client.usage = usage(stored: 5)
        await model.refresh()
        #expect(model.state == .known(usage(stored: 5), trouble: nil))
    }

    @Test func withoutAnyNumbersYet() async {
        await signIn()
        for (error, state) in [
            (AccountError.Connection(message: ""), UsageModel.State.unknown(.offline)), (.SessionEnded, .unknown(.sessionEnded)),
            (.Unavailable, .unknown(.other)), (.UnexpectedAnswer, .unsupported),
        ] {
            mac.client.error = error
            await model.refresh()
            #expect(model.state == state)
        }
        // The server has been updated.
        mac.client.error = nil
        await model.refresh()
        #expect(model.state == .known(usage(), trouble: nil))
    }

    @Test func onlyOneRequestAtATime() async throws {
        await signIn()
        let gate = Gate()
        mac.client.duringUsage = { await gate.wait() }
        let first = Task { await model.refresh() }
        try await mac.wait { mac.client.usageAsked.count == 1 }
        await model.refresh()
        #expect(mac.client.usageAsked.count == 1)
        gate.open()
        await first.value
        await model.refresh()
        #expect(mac.client.usageAsked.count == 2)
    }

    /// Also if the answer comes only then.
    @Test(arguments: [true, false])
    func nobodySeesTheNumbersOfAnotherAccount(isLate: Bool) async throws {
        await signIn()
        await model.refresh()
        let gate = Gate()
        if isLate { mac.client.duringUsage = { await gate.wait() } }
        let last = Task { await model.refresh() }
        try await mac.wait { mac.client.usageAsked.count == 2 }
        if !isLate { await last.value }

        try await SessionEnd.otherAccount.happen(on: mac)
        #expect(model.state == .asking)
        mac.client.usage = usage(stored: 7)
        let next = Task { await model.refresh() }
        try await mac.wait { mac.client.usageAsked.count == 3 }
        #expect(mac.client.usageAsked.last == "signed in")
        gate.open()
        await last.value
        await next.value
        #expect(model.state == .known(usage(stored: 7), trouble: nil))
        try await mac.flow.account.signOut()
        #expect(model.state == nil)
    }

    @Test func storageInWords() {
        let line = UsageLine.storage(usage())
        #expect(line.amount == "3.4 MB of 14 MB")
        #expect(line.note == "1 MB more each day, up to 100 MB.")
        #expect(!line.isLow && abs(line.share - 3.4 / 14) < 0.001)
        #expect(UsageLine.storage(usage(stored: 0)).amount == "0 bytes of 14 MB")

        let old = UsageLine.storage(usage(stored: 50_000_000, of: 100_000_000))
        #expect(old.note.isEmpty && !old.isLow)
        let almost = UsageLine.storage(usage(stored: 12_700_000))
        #expect(almost.isLow && almost.note.hasPrefix("This is almost full.") && almost.note.hasSuffix("up to 100 MB."))
        // An account from before there was a quota can be over it.
        let over = UsageLine.storage(usage(stored: 20_000_000))
        #expect(over.isLow && over.share == 1 && over.note.hasPrefix("This is full"))
        #expect(over.amount == "20 MB of 14 MB")
        #expect(UsageLine.storage(usage(serverIsFull: true)).note.hasPrefix("Rolltop’s server is full"))
    }

    @Test func lettersShowTheLimitThatIsNearerToFull() {
        let day = UsageLine.letters(usage(letterBytes: 6_000_000, letters: 20))
        #expect(day.amount == "6 MB of 24 MB sent today")
        #expect(day.note == "Room for more comes back bit by bit, within a day.")
        #expect(day.share == 0.25 && !day.isLow)
        let hour = UsageLine.letters(usage(letterBytes: 6_000_000, letters: 60))
        #expect(hour.amount == "60 of 120 letters sent this hour")
        #expect(hour.note == "Room for more comes back bit by bit, within an hour.")
        #expect(UsageLine.letters(usage(letterBytes: 0)).amount == "0 bytes of 24 MB sent today")
        #expect(UsageLine.letters(usage(letterBytes: 22_000_000)).note.hasPrefix("This is almost used up."))
        let full = UsageLine.letters(usage(letters: 120))
        #expect(full.isLow && full.note.hasPrefix("You can’t send more right now."))
    }
}
