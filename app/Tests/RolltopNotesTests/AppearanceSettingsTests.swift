import AppKit
import RolltopEditor
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

@MainActor
@Suite struct AppearanceSettingsTests {
    @Test func startsWithTheDefaults() {
        let domain = SettingsDomain()
        let settings = AppearanceSettings(defaults: domain.defaults, setAppearance: { _ in })
        #expect(settings.font == .sourceSerif)
        #expect(settings.textSize == 17)
        #expect(settings.theme == .system)
        #expect(settings.paragraphSpacing == .normal)
        #expect(settings.editorStyle == .standard)
        #expect(settings.checksSpelling)
    }

    @Test func choicesSurviveARelaunch() {
        let domain = SettingsDomain()
        let settings = AppearanceSettings(defaults: domain.defaults, setAppearance: { _ in })
        settings.font = .plexMono
        settings.textSize = 21
        settings.theme = .dark
        settings.paragraphSpacing = .wide
        settings.checksSpelling = false

        let relaunched = AppearanceSettings(defaults: domain.defaults, setAppearance: { _ in })
        #expect(relaunched.font == .plexMono)
        #expect(relaunched.textSize == 21)
        #expect(relaunched.theme == .dark)
        #expect(relaunched.editorStyle == EditorStyle(typeface: .plexMono, textSize: 21, paragraphSpacing: 0.5))
        #expect(relaunched.paragraphSpacing == .wide)
        #expect(!relaunched.checksSpelling)
    }

    @Test func ignoresUnusableSavedValues() {
        let domain = SettingsDomain()
        domain.defaults.set("comic-sans", forKey: "editorFont")
        domain.defaults.set(900, forKey: "editorTextSize")
        domain.defaults.set("sepia", forKey: "theme")
        domain.defaults.set("huge", forKey: "editorParagraphSpacing")
        let settings = AppearanceSettings(defaults: domain.defaults, setAppearance: { _ in })
        #expect(settings.font == .sourceSerif)
        #expect(settings.textSize == 28)
        #expect(settings.theme == .system)
        #expect(settings.paragraphSpacing == .normal)
    }

    @Test func keepsTheTextSizeWholeAndInRange() {
        let domain = SettingsDomain()
        let settings = AppearanceSettings(defaults: domain.defaults, setAppearance: { _ in })
        settings.textSize = 18.4
        #expect(settings.textSize == 18)
        #expect(settings.editorStyle.textSize == 18)
        settings.textSize = 3
        #expect(settings.textSize == 12)
    }

    @Test func themeSetsTheAppsAppearance() {
        var applied: [NSAppearance.Name?] = []
        let domain = SettingsDomain()
        let settings = AppearanceSettings(defaults: domain.defaults, setAppearance: { applied.append($0?.name) })
        settings.applyTheme()
        settings.theme = .dark
        settings.theme = .light
        settings.theme = .system
        #expect(applied == [nil, .darkAqua, .aqua, nil])
    }

    @Test func paragraphSpacingGrowsFromNoneToRoomy() {
        let spaces = ParagraphSpacing.allCases.map(\.multiple)
        #expect(spaces.first == 0)
        #expect(spaces == spaces.sorted() && Set(spaces).count == spaces.count)
        // Saved in the user's settings.
        #expect(ParagraphSpacing.allCases.map(\.rawValue) == ["none", "normal", "wide", "roomy"])
    }
}
