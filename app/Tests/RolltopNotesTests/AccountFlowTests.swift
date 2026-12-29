import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

/// The account window's steps, with stand-ins for the server and the Keychain.
@MainActor
@Suite struct AccountFlowTests {
    private let mac: TestMac
    private var client: FakeClient { mac.client }
    private var flow: AccountFlow { mac.flow }

    init() throws { mac = try TestMac() }

    private func submit() async {
        flow.submit()
        await mac.waitUntilIdle()
    }

    private func fillIn() {
        flow.name = "Ada"
        flow.address = "12 St James’s Square"
        flow.password = "old password"
        flow.newPassword = "new password"
        flow.repeatedPassword = "new password"
        flow.recoveryKey = "1. twenty\n2. four 3) Words"
    }

    /// Up to the question whether the recovery key is saved.
    private func reachConfirmation() async {
        flow.open(.signUp)
        fillIn()
        await submit()
        flow.submit()
        typeWords()
    }

    private func typeWords() {
        flow.words = flow.wordPositions.map { " " + flow.recoveryWords[$0 - 1].uppercased() }
    }

    // MARK: Signing up

    @Test func signingUpStepByStep() async throws {
        client.signUp.words = (1...24).map { "word\($0)" }.joined(separator: " ")
        flow.open(.signUp)
        #expect(flow.stopQuestion == nil)
        fillIn()
        await submit()
        #expect(flow.screen == .recoveryKey)
        #expect(client.typed == ["Ada", "12 St James’s Square", "new password"])
        #expect(flow.recoveryWords.count == 24)
        #expect(flow.newPassword.isEmpty && flow.repeatedPassword.isEmpty)
        #expect(flow.stopQuestion?.message.contains("hasn’t been created") == true)

        flow.submit()
        #expect(flow.screen == .confirmation)
        #expect(Set(flow.wordPositions).count == 3)
        #expect(flow.wordPositions.allSatisfy { (1...24).contains($0) })
        flow.showRecoveryKeyAgain()
        #expect(flow.screen == .recoveryKey)
        flow.submit()

        // A wrong word creates nothing.
        typeWords()
        flow.words[1] = "wrong"
        flow.submit()
        #expect(!flow.isWorking)
        #expect(flow.failedField == .word(1))
        #expect(mac.store.session == nil)

        typeWords()
        await submit()
        #expect(flow.screen == .done(.signedUp))
        #expect(flow.account.signedInName == "Ada")
        #expect(flow.recoveryWords.isEmpty && flow.words.isEmpty && flow.address.isEmpty)
        #expect(flow.stopQuestion == nil)
    }

    @Test func stoppingBeforeTheEndCreatesNothing() async {
        await reachConfirmation()
        // Neither the menu nor Settings can lose the recovery key.
        flow.open(.signIn)
        #expect(flow.screen == .confirmation)
        flow.stop()
        #expect(flow.screen == nil)
        #expect(client.signUp.isCancelled)
        #expect(flow.recoveryWords.isEmpty)
        #expect(flow.name.isEmpty && flow.address.isEmpty)
        #expect(flow.account.signedInName == nil)
    }

    @Test func aSignUpThatFailsSaysThatTheWordsAreOfNoUse() async {
        await reachConfirmation()
        client.signUp.error = .Connection(message: "offline")
        await submit()
        #expect(flow.screen == .confirmation)
        #expect(flow.failure?.contains("wasn’t created") == true)
        #expect(flow.failure?.contains("of no use") == true)
        #expect(flow.stopQuestion?.title == "Stop signing up?")

        // Now the account may exist, so the words may matter.
        client.signUp.error = .Unconfirmed
        await submit()
        #expect(flow.failure?.contains("Keep your recovery key") == true)
        #expect(flow.failure?.contains("of no use") == false)
        #expect(flow.stopQuestion?.message.contains("Keep your recovery key") == true)

        // The same button tries again.
        client.signUp.error = nil
        await submit()
        #expect(flow.screen == .done(.signedUp))
    }

    @Test func aNameTakenMeanwhileGoesBackToTheForm() async {
        await reachConfirmation()
        client.signUp.error = .TakenMeanwhile
        await submit()
        #expect(flow.screen == .signUp)
        #expect(flow.failure?.contains("worthless") == true)
        #expect(flow.name == "Ada")
        #expect(flow.stopQuestion == nil)
    }

    @Test func theWindowStaysWhileTheAccountIsCreated() async {
        await reachConfirmation()
        let flow = flow
        client.signUp.duringFinish = {
            #expect(!flow.canStop)
            #expect(flow.stopQuestion?.title.contains("may or may not") == true)
            flow.stop()
            #expect(flow.screen == .confirmation)
        }
        await submit()
        #expect(flow.screen == .done(.signedUp))
    }

    @Test func cancellingWhileTheServerIsAsked() async throws {
        let flow = flow
        client.duringPrepare = {
            #expect(flow.canStop)
            flow.stop()
            flow.open(.signIn)
        }
        flow.open(.signUp)
        fillIn()
        flow.submit()
        try await mac.wait { client.signUp.isCancelled && !flow.account.isWorking }
        #expect(flow.screen == .signIn)
        #expect(flow.recoveryWords.isEmpty)
        #expect(flow.failure == nil)
    }

    @Test func differentPasswordsNeverReachTheServer() {
        for screen in [AccountFlow.Screen.signUp, .resetPassword, .changePassword] {
            flow.open(screen)
            fillIn()
            flow.repeatedPassword = "new passwort"
            flow.submit()
            #expect(!flow.isWorking)
            #expect(flow.failedField == .repeatedPassword)
        }
        #expect(client.typed.isEmpty)
    }

    // MARK: Signing in

    @Test func signingInAndOut() async {
        flow.open(.signIn)
        flow.submit()
        #expect(flow.failedField == .password)
        fillIn()
        client.error = .WrongPassword
        await submit()
        #expect(flow.failure == "The name, address or password is wrong.")
        #expect(flow.failedField == .password)
        client.error = nil
        await submit()
        #expect(flow.screen == .done(.signedIn))
        #expect(client.typed == ["Ada", "12 St James’s Square", "old password"])
        #expect(flow.address.isEmpty && flow.password.isEmpty)

        flow.open(.signOut)
        await submit()
        #expect(flow.screen == .done(.signedOut))
        #expect(flow.account.signedInName == nil)
    }

    @Test func cancellingASignInKeepsTheNotesWhereTheyAre() async throws {
        let flow = flow
        client.duringSignIn = { flow.stop() }
        flow.open(.signIn)
        fillIn()
        flow.submit()
        try await mac.wait { !client.ended.isEmpty && !flow.account.isWorking }
        #expect(flow.screen == nil)
        #expect(flow.account.signedInName == nil)
        #expect(client.ended == ["signed in"])
        #expect(mac.keys.key != accountKey)
    }

    @Test func notesOfAnotherAccountAreMovedOnlyIfTheUserAgrees() async throws {
        try mac.write("Note")
        flow.open(.signIn)
        fillIn()
        await submit()
        #expect(!flow.account.hasNotesOfAnotherAccount)
        flow.open(.signOut)
        await submit()
        #expect(flow.account.hasNotesOfAnotherAccount)
        await client.waitForEnd()

        // The same account again asks nothing.
        flow.open(.signIn)
        fillIn()
        await submit()
        #expect(flow.screen == .done(.signedIn))
        flow.open(.signOut)
        await submit()

        client.accountID = "other"
        for agrees in [false, true] {
            flow.open(.signIn)
            fillIn()
            await submit()
            #expect(flow.screen == .otherNotes)
            #expect(flow.account.waitingName == "Ada")
            #expect(flow.account.signedInName == nil)
            if agrees { await submit() } else { flow.stop() }
        }
        #expect(flow.screen == .done(.signedIn))
        #expect(flow.account.signedInName == "Ada")
    }

    @Test func aMacWithoutNotesHasNothingToAskAbout() async {
        flow.open(.signIn)
        fillIn()
        await submit()
        flow.open(.signOut)
        await submit()
        client.accountID = "other"
        flow.open(.signIn)
        fillIn()
        await submit()
        #expect(flow.screen == .done(.signedIn))
    }

    // MARK: Passwords

    @Test func aForgottenPassword() async {
        flow.open(.signIn)
        fillIn()
        flow.change(to: .resetPassword)
        #expect(flow.name == "Ada" && flow.address == "12 St James’s Square")
        #expect(flow.password.isEmpty)
        fillIn()
        client.error = .RecoveryKeyUnknownWord(position: 3)
        await submit()
        #expect(flow.failedField == .recoveryKey)
        client.error = nil
        await submit()
        #expect(flow.screen == .done(.passwordReset))
        #expect(client.typed[2].split(separator: " ") == ["twenty", "four", "Words"])
        #expect(client.typed[3] == "new password")
    }

    @Test func changingThePassword() async {
        flow.open(.signIn)
        fillIn()
        await submit()
        flow.open(.changePassword)
        fillIn()
        client.error = .WrongPassword
        await submit()
        #expect(flow.failure == "The current password is wrong.")
        client.error = .PasswordTooShort(min: 10, actual: 3)
        await submit()
        #expect(flow.failedField == .newPassword)
        #expect(flow.failure == "The new password needs at least 10 characters.")
        client.error = nil
        await submit()
        #expect(flow.screen == .done(.passwordChanged))
        #expect(client.typed == ["old password", "new password"])

        // Another Mac changed it.
        client.error = .SessionEnded
        flow.open(.changePassword)
        fillIn()
        await submit()
        #expect(flow.screen == .signIn)
        #expect(flow.failure?.contains("signed out") == true)
    }

    // MARK: Other failures

    @Test func aSessionThatCannotBeSavedStillSignsIn() async {
        mac.store.isDenied = true
        await flow.restore()
        #expect(flow.restoreFailure?.contains("Access denied.") == true)
        flow.open(.signIn)
        fillIn()
        await submit()
        #expect(flow.screen == .done(.signedIn))
        #expect(flow.failure?.contains("Access denied.") == true)
        mac.store.isDenied = false
        await flow.restore()
        #expect(flow.restoreFailure == nil)
    }

    @Test(arguments: [
        (1, "a minute"), (60, "a minute"), (61, "2 minutes"), (3540, "59 minutes"), (3541, "an hour"),
        (3600, "an hour"), (3601, "2 hours"), (.max, "1193047 hours"),
    ] as [(UInt32, String)])
    func waitingTimesAreInPlainWords(seconds: UInt32, words: String) {
        let message = AccountFailure.account(.RateLimited(retryAfterSeconds: seconds)).message
        #expect(message == "Too many attempts. Try again in \(words).")
    }

    @Test func aServerWithoutAccounts() async {
        client.error = .Unavailable
        flow.open(.signUp)
        fillIn()
        await submit()
        #expect(flow.screen == .signUp)
        #expect(flow.failure == "Accounts aren’t available right now. Try again later. Your notes on this Mac work as always.")
    }
}
