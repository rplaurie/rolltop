import AppKit
@testable import Rolltop
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import SwiftUI
import Testing

@MainActor
@Suite struct SyncStatusTests {
    private let mac: TestMac

    init() throws { mac = try TestMac() }

    private var height: CGFloat {
        NSHostingView(rootView: SyncStatusView(sync: mac.sync, account: mac.flow).frame(width: 200)).fittingSize.height
    }

    @Test func showsOnlyWithAnAccount() async throws {
        #expect(height == 0)
        mac.store.session = session("token")
        await mac.flow.restore()
        #expect(height > 0)
        try await mac.wait { mac.sync.state == .synced }
        #expect(height > 0)
        try await mac.flow.account.signOut()
        #expect(height == 0)
    }

    @Test func saysThatTheKeychainIsSlow() async throws {
        let slow = SlowAnswer()
        mac.store.slowAnswer = slow
        async let restoring: Void = mac.flow.restore()
        try await mac.wait { mac.flow.isKeychainSlow }
        #expect(height > 0)
        slow.answer()
        await restoring
        #expect(height == 0)
    }

    @Test func everyStateSaysWhatIsGoingOn() {
        let states: [SyncState] = [.synced, .syncing, .offline, .delayed, .partlySynced(used: 1_900_000, limit: 2_000_000), .serverFull] + [
            .signedOut, .wrongKey, .storageFull(limit: 1 << 30), .tooLarge(titles: ["", "b", "c"], first: UUID()), .unreadable(1), .vault("disk full"),
        ].map(SyncState.problem)
        #expect(Set(states.map(\.title)).count == states.count - 1)
        #expect(Set(states.map { $0.message(waiting: 2) }).count == states.count)
        #expect(SyncState.offline.message(waiting: 1).hasPrefix("1 change is only on this Mac"))
        #expect(!SyncState.offline.message(waiting: 0).contains("0"))
        // In the units that the server counts with, so that 2,000,000 bytes aren't 1.9 MB.
        let partly = SyncState.partlySynced(used: 1_900_000, limit: 2_000_000).message(waiting: 5)
        #expect(partly.contains("1.9 MB") && partly.contains("2 MB") && partly.contains("5 changes are only on this Mac"))
    }
}
