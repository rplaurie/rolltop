import SwiftUI

/// The formatting buttons: text style, bold, italic, underline, link and lists. They show what is
/// on at the cursor. Put it in a window toolbar (`ToolbarItemGroup`) or anywhere above the editor.
public struct MarkdownToolbar: View {
    private let controller: MarkdownEditorController

    public init(controller: MarkdownEditorController) {
        self.controller = controller
    }

    public var body: some View {
        StyleMenu(controller: controller)
        button("Bold", systemImage: "bold", help: "Bold (⌘B)", command: .bold, isOn: \.isBold)
        button("Italic", systemImage: "italic", help: "Italic (⌘I)", command: .italic, isOn: \.isItalic)
        button("Underline", systemImage: "underline", help: "Underline (⌘U)", command: .underline, isOn: \.isUnderlined)
        button("Link", systemImage: "link", help: "Add, change or remove a link (⌘K)", command: .link, isOn: \.isLink)
        button("Bulleted List", systemImage: "list.bullet", help: "Bulleted list", command: .bulletList, isOn: \.isBulletList)
        button("Numbered List", systemImage: "list.number", help: "Numbered list", command: .numberedList, isOn: \.isNumberedList)
    }

    private func button(
        _ title: String, systemImage: String, help: String, command: EditorCommand, isOn: KeyPath<EditorFormatting, Bool>
    ) -> some View {
        FormatButton(title: title, systemImage: systemImage, help: help, command: command, isOn: isOn, controller: controller)
    }
}

/// Reads the formatting itself, so that moving the cursor updates only the buttons.
private struct FormatButton: View {
    let title: String
    let systemImage: String
    let help: String
    let command: EditorCommand
    let isOn: KeyPath<EditorFormatting, Bool>
    let controller: MarkdownEditorController

    var body: some View {
        Toggle(isOn: Binding(get: { controller.formatting[keyPath: isOn] }, set: { _ in controller.perform(command) })) {
            Label(title, systemImage: systemImage)
        }
        .toggleStyle(.button)
        .help(help)
    }
}

private struct StyleMenu: View {
    let controller: MarkdownEditorController

    var body: some View {
        let formatting = controller.formatting
        Menu {
            item("Heading 1", .heading(1), key: "1", isOn: formatting.headingLevel == 1)
            item("Heading 2", .heading(2), key: "2", isOn: formatting.headingLevel == 2)
            item("Heading 3", .heading(3), key: "3", isOn: formatting.headingLevel == 3)
            item("Body Text", .heading(0), key: "0", isOn: formatting.headingLevel == 0)
            Divider()
            item("Strikethrough", .strikethrough, key: "x", modifiers: [.command, .shift], isOn: formatting.isStruckThrough)
            item("Quote", .quote, isOn: formatting.isQuote)
            item("Code", .code, isOn: formatting.isCode)
        } label: {
            Label("Text Style", systemImage: "textformat.size")
        }
        .help("Headings, strikethrough, quotes and code")
    }

    private func item(
        _ title: String, _ command: EditorCommand, key: KeyEquivalent? = nil, modifiers: EventModifiers = .command, isOn: Bool
    ) -> some View {
        Toggle(title, isOn: Binding(get: { isOn }, set: { _ in controller.perform(command) }))
            .keyboardShortcut(key.map { KeyboardShortcut($0, modifiers: modifiers) })
    }
}
