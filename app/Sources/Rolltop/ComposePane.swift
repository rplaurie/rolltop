import AppKit
import RolltopEditor
import RolltopNotes
import SwiftUI

/// The letter that the user is writing, in the main pane. It looks like an open note, with whom it
/// goes to at the top and buttons above the end of the text. It covers the note or list that it
/// was started from, which is there again once the letter closes.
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
            LetterLayout {
                ScrollView {
                    AddressBlock(composer: composer, account: account, settings: settings, style: style, text: controller)
                }
                .scrollBounceBehavior(.basedOnSize)
                // A scroll bar that always shows would move the name out of line with the text.
                .scrollIndicators(.never)
                .id(composer.generation)
                Divider()
                    .overlay(Color(nsColor: Palette.line))
                    .frame(maxWidth: style.textWidth)
                    .padding(.horizontal, style.minimumHorizontalInset + 5)
                    .frame(maxWidth: .infinity)
                LetterEditor(composer: composer, style: style, controller: controller, bottomRoom: LetterBar.room(settings))
            }
        }
        .background(Color(nsColor: Palette.paper))
        .overlay(alignment: .bottomTrailing) { LetterBar(composer: composer, settings: settings) }
        .overlayPreferenceValue(NameFieldBounds.self) { bounds in
            SuggestionList(composer: composer, settings: settings, bounds: bounds) { controller.focus() }
        }
        .onExitCommand { composer.escape() }
        .onAppear {
            composer.editor = controller
            controller.onEscape = { [composer] in
                composer.escape()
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

    private var style: EditorStyle {
        var style = settings.editorStyle
        style.verticalInset = 24
        return style
    }
}

/// Whom the letter goes to, a line, and the text in the rest of the pane. The first takes the
/// height that it needs, but leaves some for the text: with a password to type and large letters,
/// it scrolls.
private struct LetterLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let needed = subviews[0].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
        let line = subviews[1].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
        let top = min(needed, bounds.height * 0.6).rounded()
        var y = bounds.minY
        for (view, height) in zip(subviews, [top, line, max(0, bounds.height - top - line)]) {
            view.place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: height))
            y += height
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
            takesFocus: !AddressBlock.takesFocus(composer),
            isEditable: !composer.isSending,
            bottomRoom: bottomRoom
        )
        .id(composer.generation)
    }
}

/// What can be done with the letter.
struct LetterBar: View {
    let composer: LetterComposer
    let settings: AppearanceSettings

    static let margin: CGFloat = 16

    /// Follows the text size, but always fits into the narrowest pane.
    static func size(_ settings: AppearanceSettings) -> CGFloat { min(max(settings.textSize - 4, 12), 16) }

    /// How much of the pane's bottom the buttons take up.
    static func room(_ settings: AppearanceSettings) -> CGFloat { (size(settings) * 2.2).rounded(.up) + 2 * margin }

    /// Not while the keys are held down: they may have been pressed for something else, such as
    /// for the password that was still missing.
    static func send(_ composer: LetterComposer, for event: NSEvent? = NSApp.currentEvent) {
        if let event, event.type == .keyDown, event.isARepeat { return }
        composer.send()
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            LetterFailure(composer: composer, settings: settings)
            HStack(spacing: 8) {
                if composer.isSending {
                    ProgressView().controlSize(.small).accessibilityLabel("Checking the password")
                }
                button("Discard", help: "Discard the letter (⇧⌘⌫)") { composer.requestDiscard() }
                button("Save Draft", help: "Save the letter in Drafts and close it (⌘S)") { composer.saveDraft() }
                button("Send", help: "Send the letter (⌘↩)") { Self.send(composer) }
                    .keyboardShortcut(.return)
            }
            .disabled(composer.isSending)
        }
        .padding(Self.margin)
        .accessibilityElement(children: .contain)
    }

    private func button(_ title: String, help: String, action: @escaping () -> Void) -> some View {
        PaperButton(title: title, font: settings.font, size: Self.size(settings), isFloating: true, action: action)
            .help(help)
    }
}

/// Why the letter wasn't sent, if it isn't about whom it goes to. It's above the text and doesn't
/// move it.
private struct LetterFailure: View {
    let composer: LetterComposer
    let settings: AppearanceSettings

    var body: some View {
        if let failure = composer.failure, composer.failedField == nil || composer.failedField == .text {
            let size = LetterBar.size(settings)
            PaperWarning(failure, size: size)
                .font(Font(settings.font.font(size: size)))
                .foregroundStyle(Color(nsColor: Palette.text))
                .frame(maxWidth: 340)
                .shadow(color: .black.opacity(0.15), radius: 4, y: 1)
        }
    }
}
