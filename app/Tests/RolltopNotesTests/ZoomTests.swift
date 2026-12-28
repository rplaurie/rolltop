import AppKit
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

@MainActor
@Suite struct ZoomTests {
    private let directory = try! TemporaryDirectory()

    private func makeSettings(textSize: Double = 17) -> AppearanceSettings {
        let settings = AppearanceSettings(defaults: savedSettings, setAppearance: { _ in })
        settings.textSize = textSize
        return settings
    }

    private var savedSettings: UserDefaults {
        UserDefaults(suiteName: directory.url.appending(path: "settings").path)!
    }

    /// A key press. `key` is what the key types with Shift taken into account.
    private func press(_ key: String, _ modifiers: NSEvent.ModifierFlags, type: NSEvent.EventType = .keyDown) -> NSEvent {
        NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0
        )!
    }

    @Test func stepsByOnePointAndSaves() {
        let settings = makeSettings()
        settings.zoom(.zoomIn)
        #expect(settings.textSize == 18)
        #expect(settings.editorStyle.textSize == 18)
        #expect(AppearanceSettings(defaults: savedSettings, setAppearance: { _ in }).textSize == 18)
        settings.zoom(.zoomOut)
        settings.zoom(.zoomOut)
        #expect(settings.textSize == 16)
        #expect(AppearanceSettings(defaults: savedSettings, setAppearance: { _ in }).textSize == 16)
    }

    @Test func stopsAtTheLimits() {
        let settings = makeSettings(textSize: 27)
        #expect(settings.canZoomIn)
        settings.zoom(.zoomIn)
        #expect(settings.textSize == 28)
        #expect(!settings.canZoomIn)
        #expect(settings.canZoomOut)
        settings.zoom(.zoomIn)
        #expect(settings.textSize == 28)

        settings.textSize = 13
        #expect(settings.canZoomOut)
        settings.zoom(.zoomOut)
        #expect(settings.textSize == 12)
        #expect(!settings.canZoomOut)
        #expect(settings.canZoomIn)
        settings.zoom(.zoomOut)
        #expect(settings.textSize == 12)
    }

    @Test(arguments: [12.0, 17, 28]) func actualSizeGoesBackToTheStandardSize(from size: Double) {
        let settings = makeSettings(textSize: size)
        settings.zoom(.actualSize)
        #expect(settings.textSize == AppearanceSettings.standardTextSize)
    }

    @Test(arguments: [NSEvent.ModifierFlags.command, .control]) func recognisesTheShortcuts(modifier: NSEvent.ModifierFlags) {
        #expect(ZoomCommand(press("=", modifier)) == .zoomIn)
        #expect(ZoomCommand(press("+", [modifier, .shift])) == .zoomIn)
        #expect(ZoomCommand(press("-", modifier)) == .zoomOut)
        // The numeric keypad, and Caps Lock.
        #expect(ZoomCommand(press("+", [modifier, .numericPad])) == .zoomIn)
        #expect(ZoomCommand(press("-", [modifier, .numericPad])) == .zoomOut)
        #expect(ZoomCommand(press("=", [modifier, .capsLock])) == .zoomIn)
        // Keyboards where + has a key of its own, such as German ones. = is then
        // Shift with another key.
        #expect(ZoomCommand(press("+", modifier)) == .zoomIn)
        #expect(ZoomCommand(press("=", [modifier, .shift])) == nil)
    }

    @Test func leavesOtherKeysAlone() {
        #expect(ZoomCommand(press("0", .control)) == .actualSize)
        // Body text, in the editor.
        #expect(ZoomCommand(press("0", .command)) == nil)
        for key in ["+", "=", "-", "0"] {
            #expect(ZoomCommand(press(key, [])) == nil)
            #expect(ZoomCommand(press(key, .shift)) == nil)
            #expect(ZoomCommand(press(key, .option)) == nil)
            #expect(ZoomCommand(press(key, [.command, .option])) == nil)
            #expect(ZoomCommand(press(key, [.command, .control])) == nil)
        }
        #expect(ZoomCommand(press("1", .control)) == nil)
        #expect(ZoomCommand(press("=", .command, type: .keyUp)) == nil)
    }

    @Test func keysZoomAndAreUsedUpAtTheLimits() {
        let settings = makeSettings(textSize: 27)
        #expect(settings.zoom(for: press("=", .control)))
        #expect(settings.textSize == 28)
        #expect(settings.zoom(for: press("=", .control)))
        #expect(settings.textSize == 28)
        #expect(!settings.zoom(for: press("a", .control)))
        #expect(settings.zoom(for: press("0", .control)))
        #expect(settings.textSize == 17)
    }
}
