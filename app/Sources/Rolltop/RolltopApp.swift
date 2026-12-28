import AppKit
import RolltopCore
import RolltopEditor
import SwiftUI

@main
struct RolltopApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        WindowGroup("Rolltop") {
            ContentView()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when run as a bare executable (`swift run`) rather than from Rolltop.app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

/// A sample note in the editor, until the notes window replaces it.
struct ContentView: View {
    @State private var text = ContentView.sample
    @State private var controller = MarkdownEditorController()
    private let version = coreVersion()

    var body: some View {
        MarkdownEditor(text: $text, controller: controller)
            .frame(minWidth: 480, minHeight: 360)
            .navigationSubtitle(version)
            .toolbar {
                ToolbarItemGroup {
                    MarkdownToolbar(controller: controller)
                }
            }
    }

    static let sample = """
    # A note to try the editor

    Rolltop stores notes as **Markdown**. The marks stay visible, dimmed, \
    so what you see is exactly what's saved. Try *italic*, ***both***, or a \
    [link](https://example.com) (⌘-click to open it).

    ## Lists

    - Press Enter to continue a list
    - Press Enter on an empty item to end it
      - Nested items keep their indent

    1. Numbered lists count up
    2. And renumber when you add an item in the middle

    ### Shortcuts

    ⌘B bold, ⌘I italic, ⌘K link, ⌘1 to ⌘3 headings, ⌘0 body text. Paste \
    rich text from a web page and it becomes Markdown; images are refused.
    """
}
