import AppKit

/// Makes the text bigger or smaller, one point at a time.
public enum ZoomCommand: Sendable {
    case zoomIn
    case zoomOut
    case actualSize

    /// The command for a key press, if it's one of the zoom shortcuts: ⌘ or ⌃
    /// with + or −, and ⌃0. ⌘0 isn't one, because it means body text in the editor.
    ///
    /// Zooming in also works without Shift where + shares its key with =.
    public init?(_ event: NSEvent) {
        guard event.type == .keyDown else { return nil }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let main = modifiers.subtracting(.shift)
        guard main == .command || main == .control else { return nil }
        // The character includes the effect of Shift, so this suits any layout.
        switch event.charactersIgnoringModifiers {
        case "+": self = .zoomIn
        case "=" where !modifiers.contains(.shift): self = .zoomIn
        case "-": self = .zoomOut
        case "0" where main == .control: self = .actualSize
        default: return nil
        }
    }
}

extension AppearanceSettings {
    public var canZoomIn: Bool { textSize < Self.textSizes.upperBound }
    public var canZoomOut: Bool { textSize > Self.textSizes.lowerBound }

    public func zoom(_ command: ZoomCommand) {
        // `textSize` keeps itself in range.
        switch command {
        case .zoomIn: textSize += 1
        case .zoomOut: textSize -= 1
        case .actualSize: textSize = Self.standardTextSize
        }
    }

    /// Zooms if `event` is a zoom shortcut. Returns whether it was one, even if the
    /// text was as big or small as it gets.
    public func zoom(for event: NSEvent) -> Bool {
        guard let command = ZoomCommand(event) else { return false }
        zoom(command)
        return true
    }
}
