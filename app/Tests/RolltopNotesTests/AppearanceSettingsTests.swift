import AppKit
import RolltopEditor
@testable import RolltopNotes
import Testing

@MainActor
@Suite struct AppearanceSettingsTests {
    /// Saved settings in a file of their own. A named domain would leave a file
    /// in the user's Preferences folder, even after its removal.
    private final class Domain {
        private let directory = try! TemporaryDirectory()
        /// The settings as a newly launched app reads them.
        var defaults: UserDefaults { UserDefaults(suiteName: directory.url.appending(path: "settings").path)! }
    }

    @Test func startsWithTheDefaults() {
        let domain = Domain()
        let settings = AppearanceSettings(defaults: domain.defaults, setAppearance: { _ in })
        #expect(settings.font == .sourceSerif)
        #expect(settings.textSize == 17)
        #expect(settings.theme == .system)
        #expect(settings.editorStyle == .standard)
    }

    @Test func choicesSurviveARelaunch() {
        let domain = Domain()
        let settings = AppearanceSettings(defaults: domain.defaults, setAppearance: { _ in })
        settings.font = .plexMono
        settings.textSize = 21
        settings.theme = .dark

        let relaunched = AppearanceSettings(defaults: domain.defaults, setAppearance: { _ in })
        #expect(relaunched.font == .plexMono)
        #expect(relaunched.textSize == 21)
        #expect(relaunched.theme == .dark)
        #expect(relaunched.editorStyle == EditorStyle(typeface: .plexMono, textSize: 21))
    }

    @Test func ignoresUnusableSavedValues() {
        let domain = Domain()
        domain.defaults.set("comic-sans", forKey: "editorFont")
        domain.defaults.set(900, forKey: "editorTextSize")
        domain.defaults.set("sepia", forKey: "theme")
        let settings = AppearanceSettings(defaults: domain.defaults, setAppearance: { _ in })
        #expect(settings.font == .sourceSerif)
        #expect(settings.textSize == 28)
        #expect(settings.theme == .system)
    }

    @Test func keepsTheTextSizeWholeAndInRange() {
        let domain = Domain()
        let settings = AppearanceSettings(defaults: domain.defaults, setAppearance: { _ in })
        settings.textSize = 18.4
        #expect(settings.textSize == 18)
        #expect(settings.editorStyle.textSize == 18)
        settings.textSize = 3
        #expect(settings.textSize == 12)
    }

    @Test func themeSetsTheAppsAppearance() {
        var applied: [NSAppearance.Name?] = []
        let domain = Domain()
        let settings = AppearanceSettings(defaults: domain.defaults, setAppearance: { applied.append($0?.name) })
        settings.applyTheme()
        settings.theme = .dark
        settings.theme = .light
        settings.theme = .system
        #expect(applied == [nil, .darkAqua, .aqua, nil])
    }
}
