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

    @Test func showsOnlyAnIcon() async throws {
        mac.store.session = session("token")
        await mac.flow.restore()
        try await mac.wait { mac.sync.state == .synced }
        let view = NSHostingView(rootView: SyncStatusView(sync: mac.sync, account: mac.flow))
        let size = view.fittingSize
        #expect(size.width < 60 && size.height < 60)
        mac.client.onSync = { _, _, _ in throw SyncError.SignedOut }
        mac.sync.syncNow()
        try await mac.wait { mac.sync.state == .problem(.signedOut) }
        #expect(view.fittingSize == size)
    }

    /// Without colors too.
    @Test func aProblemHasAnIconOfItsOwn() {
        let others: [SyncState] = [.synced, .syncing, .offline, .delayed, .partlySynced(used: 1, limit: 2), .serverFull]
        let problem = SyncState.problem(.signedOut)
        #expect(problem.isProblem && !others.contains { $0.isProblem })
        #expect(!others.map(\.icon).contains(problem.icon))
        for state in others + [problem] {
            #expect(NSImage(systemSymbolName: state.icon, accessibilityDescription: nil) != nil)
        }
    }

    @Test func theOpenDetailsFollowTheVault() async throws {
        mac.store.session = session("token")
        await mac.flow.restore()
        try await mac.wait { mac.sync.state == .synced }
        let details = SyncDetails(sync: mac.sync, account: mac.flow, state: .offline) {}
        let window = try await KeyWindow.open(details, width: 300, height: 300)
        defer { window.close() }
        let view = try #require(window.contentView as? NSHostingView<SyncDetails>)
        let height = view.fittingSize.height
        // As a running sync does it: only the vault changes. With something that waits, the text
        // is longer.
        _ = try mac.app.vault?.createNote(parentId: nil, title: "One", body: "One")
        try await mac.wait { view.fittingSize.height > height }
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
