import AppKit
import RolltopEditor
import RolltopNotes
import SwiftUI

/// The letter that the user is writing, in the main pane. It looks like an open note, with
/// buttons above the end of the text. It covers the note or list that it was started from, which
/// is there again once the letter closes.
struct ComposePane: View {
    @Bindable var composer: LetterComposer
    let account: AccountFlow
    let settings: AppearanceSettings
    /// The letter's editor, for the toolbar.
    let controller: MarkdownEditorController

    var body: some View {
        VStack(spacing: 0) {
            if let failure = composer.saveFailure {
                Banner("Not saved. \(failure)", systemImage: "exclamationmark.triangle.fill", isWarning: true) {
                    Button("Try Again") { composer.save() }
                }
            }
            if composer.isDraftGone {
                Banner("This draft was sent, moved or deleted on another Mac. If you change it, it comes back.", systemImage: "trash") {
                    Button("Close Letter") { composer.leave() }
                }
            }
            LetterEditor(composer: composer, style: settings.editorStyle, controller: controller, bottomRoom: LetterBar.room(settings))
        }
        .background(Color(nsColor: Palette.paper))
        .overlay(alignment: .bottomTrailing) { LetterBar(composer: composer, account: account, settings: settings) }
        .onExitCommand { composer.leave() }
        .onAppear {
            composer.editor = controller
            controller.onEscape = { [composer] in
                composer.leave()
                return true
            }
        }
        .onChange(of: composer.isSending) {
            // A new editor would forget the undo steps.
            controller.textView?.isEditable = !composer.isSending
        }
        .alert("This letter couldn’t be kept as a draft", isPresented: $composer.isLeavingBlocked) {
            Button("Keep Editing", role: .cancel) {}
            Button("Discard Changes", role: .destructive) { composer.closeWithoutSaving() }
        } message: {
            Text(composer.saveFailure ?? "")
        }
        .alert("Discard this letter?", isPresented: $composer.isAskingToDiscard) {
            Button("Discard", role: .destructive) { composer.discard() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You can’t undo this.")
        }
    }
}

/// The letter's text. A view of its own, so that typing updates nothing else.
private struct LetterEditor: View {
    let composer: LetterComposer
    let style: EditorStyle
    let controller: MarkdownEditorController
    let bottomRoom: CGFloat

    var body: some View {
        MarkdownEditor(
            text: Binding(get: { composer.text }, set: { [generation = composer.generation] in
                composer.edit($0, generation: generation)
            }),
            style: style,
            controller: controller,
            takesFocus: true,
            isEditable: !composer.isSending,
            bottomRoom: bottomRoom
        )
        .id(composer.generation)
    }
}

/// What can be done with the letter.
struct LetterBar: View {
    let composer: LetterComposer
    let account: AccountFlow
    let settings: AppearanceSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let margin: CGFloat = 16

    /// Follows the text size, but always fits into the narrowest pane.
    private static func size(_ settings: AppearanceSettings) -> CGFloat { min(max(settings.textSize - 4, 12), 16) }

    /// How much of the pane's bottom the buttons take up.
    static func room(_ settings: AppearanceSettings) -> CGFloat { (size(settings) * 2.2).rounded(.up) + 2 * margin }

    var body: some View {
        HStack(spacing: 8) {
            button("Discard", help: "Discard the letter (⇧⌘⌫)") { composer.requestDiscard() }
            button("Save Draft", help: "Save the letter in Drafts and close it (⌘S)") { composer.saveDraft() }
            button("Send…", help: "Choose whom to send it to (⌘↩)") { composer.askToSend() }
                .keyboardShortcut(.return)
                .popover(isPresented: isAsking, arrowEdge: .top) {
                    SendPopover(composer: composer, account: account, settings: settings)
                }
                .transaction { if reduceMotion { $0.disablesAnimations = true } }
        }
        .disabled(composer.isSending)
        .padding(Self.margin)
        .accessibilityElement(children: .contain)
    }

    private var isAsking: Binding<Bool> {
        Binding(get: { composer.isAskingToSend }, set: { if !$0 { composer.stopAskingToSend() } })
    }

    private func button(_ title: String, help: String, action: @escaping () -> Void) -> some View {
        PaperButton(title: title, font: settings.font, size: Self.size(settings), isFloating: true, action: action)
            .help(help)
    }
}
