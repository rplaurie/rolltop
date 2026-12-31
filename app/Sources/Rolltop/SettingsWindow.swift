import AppKit
import SwiftUI

struct SettingsCommands: Commands {
    @Environment(\.openSettings) private var openSettings

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { SettingsWindow.open { openSettings() } }
                .keyboardShortcut(",")
        }
    }
}

/// On macOS 15 SwiftUI can leave Settings behind the notes, even when asked to open it again.
struct SettingsWindow: NSViewRepresentable {
    private static weak var reader: Reader?

    static func open(_ openSettings: () -> Void) {
        // SwiftUI may reuse the window without attaching its views again.
        let existing = reader
        openSettings()
        existing?.bringForward()
    }

    func makeNSView(context: Context) -> Reader {
        let view = Reader()
        Self.reader = view
        return view
    }

    func updateNSView(_ view: Reader, context: Context) {}

    final class Reader: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { bringForward() }
        }

        func bringForward() {
            // Let the click and SwiftUI's own window ordering finish first.
            DispatchQueue.main.async { [weak self] in
                guard let window = self?.window, window.isVisible else { return }
                window.makeKeyAndOrderFront(nil)
            }
        }
    }
}
