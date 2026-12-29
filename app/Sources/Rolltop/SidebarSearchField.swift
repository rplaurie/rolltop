import RolltopEditor
import RolltopNotes
import SwiftUI

/// The search field at the top of the sidebar.
struct SidebarSearchField: View {
    @Binding var text: String
    var focusedPane: FocusState<Pane?>.Binding

    var body: some View {
        let isFocused = focusedPane.wrappedValue == .search
        let shape = RoundedRectangle(cornerRadius: 8)
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Color(nsColor: Palette.secondaryText))
                .accessibilityHidden(true)
            TextField("Search", text: $text, prompt: Text("Search").foregroundStyle(Color(nsColor: Palette.secondaryText)))
                .textFieldStyle(.plain)
                .foregroundStyle(Color(nsColor: Palette.text))
                .focused(focusedPane, equals: .search)
                .accessibilityAddTraits(.isSearchField)
                // Without a text to clear, Escape is for whatever else wants it.
                .onExitCommand(perform: text.isEmpty ? nil : { text = "" })
            if !text.isEmpty {
                Button {
                    text = ""
                    focusedPane.wrappedValue = .search
                } label: {
                    Label("Clear Search", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color(nsColor: Palette.secondaryText))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color(nsColor: Palette.panel), in: shape)
        .overlay {
            shape.strokeBorder(Color(nsColor: isFocused ? Palette.secondaryText : Palette.line), lineWidth: isFocused ? 2 : 1)
        }
        .contentShape(shape)
        .onTapGesture { focusedPane.wrappedValue = .search }
    }
}
