import RolltopEditor
import RolltopNotes
import SwiftUI

/// A field in the writing font, with its label above it, and a hint and what is wrong with
/// it below. Everything grows with `size`.
struct PaperField<Field: View, Failure: View>: View {
    let label: String
    var hint: String?
    let isFocused: Bool
    let font: EditorFont
    let size: CGFloat
    @ViewBuilder let field: () -> Field
    @ViewBuilder let failure: () -> Failure

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        VStack(alignment: .leading, spacing: size * 0.35) {
            // The field has the same label for VoiceOver.
            Text(label).accessibilityHidden(true)
            field()
                .textFieldStyle(.plain)
                .accessibilityHint(hint ?? "")
                .padding(.horizontal, size * 0.6)
                .padding(.vertical, size * 0.45)
                .background(Color(nsColor: Palette.panel), in: shape)
                .overlay {
                    shape.strokeBorder(Color(nsColor: Palette.secondaryText).opacity(isFocused ? 1 : 0.6), lineWidth: isFocused ? 2 : 1)
                }
            if let hint { PaperNote(hint, font: font, size: size).accessibilityHidden(true) }
            failure()
        }
    }
}

/// Smaller, less important text.
struct PaperNote: View {
    let text: String
    let font: EditorFont
    let size: CGFloat

    init(_ text: String, font: EditorFont, size: CGFloat) {
        self.text = text
        self.font = font
        self.size = size
    }

    var body: some View {
        Text(text)
            .font(Font(font.font(size: max(size - 2, 11))))
            .foregroundStyle(Color(nsColor: Palette.secondaryText))
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// What went wrong, or what the user should know first.
struct PaperWarning: View {
    let message: String
    let size: CGFloat

    init(_ message: String, size: CGFloat) {
        self.message = message
        self.size = size
    }

    var body: some View {
        Text(message)
            .lineSpacing(size * 0.25)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .padding(size * 0.8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: Palette.warning), in: RoundedRectangle(cornerRadius: 8))
    }
}

extension AppearanceSettings {
    /// The text size of windows that ask the user something: a little smaller than the
    /// notes, but always readable.
    var formTextSize: CGFloat { max(textSize - 2, 12) }
}
