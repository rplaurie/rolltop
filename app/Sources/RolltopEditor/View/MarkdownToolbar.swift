import SwiftUI

/// The formatting buttons: heading level, bold, italic, underline, link and lists.
/// Put it in a window toolbar (`ToolbarItemGroup`) or anywhere above the editor.
public struct MarkdownToolbar: View {
    private let controller: MarkdownEditorController

    public init(controller: MarkdownEditorController) {
        self.controller = controller
    }

    public var body: some View {
        Menu {
            Button("Heading 1") { controller.perform(.heading(1)) }
                .keyboardShortcut("1", modifiers: .command)
            Button("Heading 2") { controller.perform(.heading(2)) }
                .keyboardShortcut("2", modifiers: .command)
            Button("Heading 3") { controller.perform(.heading(3)) }
                .keyboardShortcut("3", modifiers: .command)
            Divider()
            Button("Body Text") { controller.perform(.heading(0)) }
                .keyboardShortcut("0", modifiers: .command)
        } label: {
            Label("Heading", systemImage: "textformat.size")
        }
        .help("Heading level")

        button("Bold", systemImage: "bold", help: "Bold (⌘B)", command: .bold)
        button("Italic", systemImage: "italic", help: "Italic (⌘I)", command: .italic)
        button("Underline", systemImage: "underline", help: "Underline (⌘U)", command: .underline)
        button("Link", systemImage: "link", help: "Link (⌘K)", command: .link)
        button("Bulleted List", systemImage: "list.bullet", help: "Bulleted list", command: .bulletList)
        button("Numbered List", systemImage: "list.number", help: "Numbered list", command: .numberedList)
    }

    private func button(_ title: String, systemImage: String, help: String, command: EditorCommand) -> some View {
        Button {
            controller.perform(command)
        } label: {
            Label(title, systemImage: systemImage)
        }
        .help(help)
    }
}
