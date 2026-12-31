import RolltopEditor
import SwiftUI

/// The quiet row below the sidebar's list: how syncing is going, and the way to Settings.
struct SidebarFooter: View {
    /// Shows nothing without an account. Settings stays where it is then.
    let syncStatus: SyncStatusView?
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        HStack(spacing: 0) {
            // As wide as what Settings leaves.
            syncStatus.frame(maxWidth: .infinity, alignment: .leading)
            SettingsButton { SettingsWindow.open { openSettings() } }
                .padding(.vertical, 8)
                .padding(.trailing, 8)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        // The list scrolls behind this.
        .background(Color(nsColor: Palette.sidebar))
    }
}

struct SettingsButton: View {
    let open: () -> Void

    var body: some View {
        Button(action: open) { Image(systemName: "gearshape") }
            .buttonStyle(SidebarIconButtonStyle())
            .help("Settings (⌘,)")
            .accessibilityLabel("Settings")
    }
}

/// An icon that gets a darker background under the pointer, and again as soon as the
/// mouse button is down.
struct SidebarIconButtonStyle: ButtonStyle {
    static let size: CGFloat = 28
    /// The icon's color while the pointer is elsewhere.
    var color = Palette.secondaryText

    func makeBody(configuration: Configuration) -> some View {
        HoverableIcon(configuration: configuration, color: color)
    }

    private struct HoverableIcon: View {
        let configuration: Configuration
        let color: NSColor
        @State private var isHovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 8)
            configuration.label
                .foregroundStyle(Color(nsColor: isHovered || configuration.isPressed ? Palette.text : color))
                .frame(width: SidebarIconButtonStyle.size, height: SidebarIconButtonStyle.size)
                .background { shape.fill(Color(nsColor: Palette.text)).opacity(configuration.isPressed ? 0.14 : isHovered ? 0.07 : 0) }
                .contentShape(shape)
                .onHover { isHovered = $0 }
        }
    }
}
