import RolltopEditor
import SwiftUI

/// A button in the writing font, on the note list's highlight colour. Tab always reaches
/// it, and Space and Return press it.
struct PaperButton: View {
    let title: String
    /// Shows in place of the title, which is then only for VoiceOver.
    var systemImage: String?
    let font: EditorFont
    var size: CGFloat = 17
    /// Without the coloured shape, for what matters less.
    var isQuiet = false
    /// Smaller, for above a text.
    var isFloating = false
    let action: () -> Void
    @State private var isHovered = false
    @FocusState private var isFocused: Bool
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            if let systemImage { Label(title, systemImage: systemImage).labelStyle(.iconOnly) } else { Text(title) }
        }
            .buttonStyle(PaperButtonStyle(
                font: Font(font.font(size: size)), size: size, isQuiet: isQuiet, isFloating: isFloating,
                isHovered: isHovered && isEnabled, isFocused: isFocused
            ))
            .onHover { isHovered = $0 }
            // Otherwise Tab stops here only with the system's keyboard navigation on.
            // The focus is then around the button, which doesn't get the keys itself.
            .focusable(isEnabled)
            .focused($isFocused)
            .focusEffectDisabled()
            .onKeyPress(keys: [.space, .return], phases: .down) { _ in
                guard isEnabled else { return .ignored }
                action()
                return .handled
            }
    }
}

/// The fill gets stronger under the pointer, and again while pressed. The outline is
/// thicker with the keyboard focus.
private struct PaperButtonStyle: ButtonStyle {
    let font: Font
    let size: CGFloat
    let isQuiet: Bool
    let isFloating: Bool
    let isHovered: Bool
    let isFocused: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: isQuiet ? 6 : 10)
        configuration.label
            .font(font)
            .fixedSize()
            .foregroundStyle(Color(nsColor: isQuiet ? Palette.link : Palette.text))
            .opacity(isEnabled ? 1 : 0.5)
            .padding(.horizontal, size * (isQuiet ? 0.5 : isFloating ? 0.9 : 1.3))
            .padding(.vertical, size * (isQuiet ? 0.25 : isFloating ? 0.4 : 0.65))
            .background {
                if !isQuiet {
                    // The shadow only shows that it's above the text.
                    shape.fill(Color(nsColor: Palette.selection))
                        .shadow(color: .black.opacity(isFloating ? 0.15 : 0), radius: isFloating ? 4 : 0, y: isFloating ? 1 : 0)
                }
                shape.fill(Color(nsColor: Palette.text)).opacity(configuration.isPressed ? 0.16 : isHovered ? 0.07 : 0)
                if isFocused || !isQuiet {
                    shape.strokeBorder(Color(nsColor: isFocused ? Palette.secondaryText : Palette.line), lineWidth: isFocused ? 2 : 1)
                }
            }
            .contentShape(shape)
    }
}
