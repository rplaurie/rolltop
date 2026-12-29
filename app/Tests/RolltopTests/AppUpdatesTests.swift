@testable import Rolltop
import Testing

@MainActor
@Suite struct AppUpdatesTests {
    /// As in a build without app/Resources/update-key.txt, and with `swift run`. The menu then
    /// has no item for updates.
    @Test func areOffWithoutAKey() {
        #expect(AppUpdates(info: nil) == nil)
        #expect(AppUpdates(info: ["CFBundleVersion": "1.0.0"]) == nil)
        #expect(!AppUpdates.isSetUp(in: ["SUFeedURL": "https://example.com/appcast.xml", "SUPublicEDKey": ""]))
    }

    @Test func areOnWithAFeedAndAKey() {
        #expect(AppUpdates.isSetUp(in: ["SUFeedURL": "https://example.com/appcast.xml", "SUPublicEDKey": "key"]))
    }
}
