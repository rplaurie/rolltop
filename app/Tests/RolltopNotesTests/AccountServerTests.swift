import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

private let server = ProcessInfo.processInfo.environment["ROLLTOP_TEST_SERVER"]
private let serverWithoutSecrets = ProcessInfo.processInfo.environment["ROLLTOP_TEST_SERVER_WITHOUT_SECRETS"]

/// The account window's steps with the real client, against the Worker in `cf dev`.
/// `scripts/test-server.sh swift test …` starts it.
@MainActor
@Suite(.enabled(if: server != nil, "There is no local server. Run this with scripts/test-server.sh."))
struct AccountServerTests {
    private let address = "12 St James’s Square, London"

    private func submit(_ mac: TestMac) async {
        mac.flow.submit()
        await mac.waitUntilIdle()
    }

    private func signIn(_ mac: TestMac, name: String, password: String) async {
        mac.flow.open(.signIn)
        mac.flow.name = name
        mac.flow.address = address
        mac.flow.password = password
        await submit(mac)
    }

    @Test func oneAccountOnTwoMacs() async throws {
        let client = try AccountClient.withServer(url: #require(server))
        let name = "Swift Test \(UUID().uuidString)"
        let first = try TestMac(client: client), flow = first.flow
        try first.write("From the first Mac")

        // Signing up, with a password that is too short at first.
        flow.open(.signUp)
        flow.name = name
        flow.address = address
        flow.newPassword = "too short"
        flow.repeatedPassword = "too short"
        await submit(first)
        #expect(flow.failedField == .newPassword)
        flow.newPassword = "first password"
        flow.repeatedPassword = "first password"
        await submit(first)
        #expect(flow.failure == nil)
        try #require(flow.screen == .recoveryKey)
        let recoveryKey = flow.recoveryWords
        #expect(recoveryKey.count == 24)
        flow.submit()
        flow.words = flow.wordPositions.map { recoveryKey[$0 - 1] }
        await submit(first)
        #expect(flow.screen == .done(.signedUp))
        #expect(flow.account.signedInName == name)

        // Another Mac, with a wrong password first.
        let second = try TestMac(client: client)
        try second.write("From the second Mac")
        await signIn(second, name: name, password: "wrong password")
        #expect(second.flow.failure == "The name, address or password is wrong.")
        await signIn(second, name: name, password: "wrong password")
        second.flow.password = "first password"
        await submit(second)
        #expect(second.flow.screen == .done(.signedIn))
        #expect(second.keys.key == first.keys.key)
        #expect(second.app.notes?.notes.map(\.title) == ["From the second Mac"])

        // Forgetting the password there, with the words as they were printed.
        second.flow.open(.signOut)
        await submit(second)
        second.flow.open(.resetPassword)
        second.flow.name = name
        second.flow.address = address
        second.flow.recoveryKey = recoveryKey.enumerated().map { "\($0 + 1). \($1)" }.joined(separator: "\n")
        second.flow.newPassword = "second password"
        second.flow.repeatedPassword = "second password"
        await submit(second)
        #expect(second.flow.screen == .done(.passwordReset))

        // That signed out the first Mac, which finds out when it needs the server.
        flow.open(.changePassword)
        flow.password = "second password"
        flow.newPassword = "third password"
        flow.repeatedPassword = "third password"
        await submit(first)
        #expect(flow.screen == .signIn)
        #expect(flow.account.signedInName == nil)
        #expect(first.app.notes?.notes.map(\.title) == ["From the first Mac"])
    }

    @Test func whatIsUsed() async throws {
        let mac = try TestMac(client: AccountClient.withServer(url: #require(server)))
        let account = mac.flow.account, model = mac.flow.usage
        try mac.write("A note")
        try await account.startSignUp(name: "Usage Test \(UUID().uuidString)", address: address, password: "first password")
        try await account.finishSignUp()
        await model.refresh()
        guard case .known(let new, trouble: nil) = model.state else { return #expect(model.state == nil) }
        #expect(new.storage.limit == 2_000_000 && new.letterBytes.limit == 12_000_000)

        mac.sync.syncNow()
        try await mac.wait { mac.sync.state == .synced }
        await model.refresh()
        guard case .known(let synced, trouble: nil) = model.state else { return #expect(model.state == nil) }
        #expect(synced.storage.used > 200)
        #expect(synced.letterBytes.used == 0 && synced.letters.used == 0)
    }

    /// The local lock with the real Argon2id, on a Mac that forgets its password.
    @Test func theLock() async throws {
        let client = try AccountClient.withServer(url: #require(server))
        let name = "Lock Test \(UUID().uuidString)"
        let mac = try TestMac(client: client, wrapper: Argon2Wrapper()), account = mac.flow.account
        try mac.write("A note")
        try await account.startSignUp(name: name, address: address, password: "first password")
        let recoveryKey = try #require(account.recoveryKey)
        try await account.finishSignUp()
        await #expect(throws: AccountFailure.account(.WrongPassword)) { try await account.turnOnLock(password: "first passwort") }
        #expect(!account.isLockOn)
        try await account.turnOnLock(password: "first password")

        // Checking the password left the session as it was.
        try await account.changePassword(current: "first password", new: "second password")
        try account.lockNow()
        #expect(await mac.unlock(password: "first password") == "That isn’t the password.")
        #expect(await mac.unlock(password: "second password") == nil)
        #expect(account.signedInName == name)

        let next = try await mac.relaunched()
        #expect(next.flow.account.lockedName == name)
        try await next.flow.account.resetPassword(
            name: name, address: address, recoveryKey: recoveryKey, newPassword: "third password"
        )
        #expect(next.app.notes?.notes.map(\.title) == ["A note"])
        let last = try await next.relaunched()
        #expect(await last.unlock(password: "third password") == nil)
        try await last.flow.account.turnOffLock(password: "third password")
        #expect(try await last.relaunched().app.notes?.notes.map(\.title) == ["A note"])
    }

    @Test func aServerWithoutAccounts() async throws {
        let mac = try TestMac(client: AccountClient.withServer(url: #require(serverWithoutSecrets)))
        await signIn(mac, name: "Ada Lovelace", password: "password")
        #expect(mac.flow.screen == .signIn)
        #expect(mac.flow.failure?.hasPrefix("Accounts aren’t available right now.") == true)
    }
}
