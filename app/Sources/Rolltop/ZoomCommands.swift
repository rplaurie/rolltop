import AppKit
import RolltopNotes
import SwiftUI

/// The View menu's text size items.
struct ZoomCommands: Commands {
    let settings: AppearanceSettings

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Button("Zoom In") { settings.zoom(.zoomIn) }
                .keyboardShortcut("+")
                .disabled(!settings.canZoomIn)
            Button("Zoom Out") { settings.zoom(.zoomOut) }
                .keyboardShortcut("-")
                .disabled(!settings.canZoomOut)
            Button("Actual Size") { settings.zoom(.actualSize) }
                .keyboardShortcut("0", modifiers: .control)
            Divider()
        }
    }

    /// Makes the zoom shortcuts work wherever the keyboard focus is. A menu item
    /// has only one shortcut, and each command has several. Call once, at launch.
    @MainActor
    static func handleKeys(for settings: AppearanceSettings) {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            settings.zoom(for: event) ? nil : event
        }
    }
}
