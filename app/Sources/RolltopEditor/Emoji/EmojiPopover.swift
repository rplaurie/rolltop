import AppKit
import SwiftUI

/// Where the popover goes. Rectangles are in screen coordinates, y up.
enum EmojiPopoverPlacement {
    static let gap: CGFloat = 4

    /// Below `anchor`, lined up with its left edge; above it when there's no
    /// room below, and moved sideways to stay on the screen.
    static func frame(size: NSSize, anchor: NSRect, screen: NSRect) -> NSRect {
        var origin = NSPoint(x: anchor.minX, y: anchor.minY - gap - size.height)
        if origin.y < screen.minY, anchor.maxY + gap + size.height <= screen.maxY {
            origin.y = anchor.maxY + gap
        }
        origin.x = max(screen.minX, min(origin.x, screen.maxX - size.width))
        return NSRect(origin: origin, size: size)
    }
}

/// The list of matches, in a child window that never takes the keyboard: the
/// text view keeps focus and passes on the keys the popover needs.
@MainActor
final class EmojiPopover {
    private let panel: NSPanel
    private let list: EmojiList.Model

    init(onPick: @escaping (Int) -> Void) {
        list = EmojiList.Model(onPick: onPick)
        panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.contentView = Self.makeContentView(list)
    }

    static func makeContentView(_ list: EmojiList.Model) -> NSView {
        let background = NSVisualEffectView()
        background.material = .popover
        background.state = .active
        background.maskImage = roundedMask(radius: EmojiList.cornerRadius)
        let content = HostingView(rootView: EmojiList(model: list))
        content.sizingOptions = []
        content.autoresizingMask = [.width, .height]
        background.addSubview(content)
        return background
    }

    func show(_ matches: [EmojiMatch], selectedIndex: Int, anchor: NSRect, parent: NSWindow, appearance: NSAppearance) {
        let changed = list.matches != matches || list.selectedIndex != selectedIndex
        list.matches = matches
        list.selectedIndex = selectedIndex
        panel.appearance = appearance
        panel.setContentSize(EmojiList.size(rows: matches.count))
        move(to: anchor, screen: parent.screen)
        if panel.parent !== parent { parent.addChildWindow(panel, ordered: .above) }
        panel.invalidateShadow()
        if changed { announceSelection(in: parent) }
    }

    func move(to anchor: NSRect, screen: NSScreen?) {
        let size = panel.frame.size
        let visible = (screen ?? .main)?.visibleFrame ?? anchor
        panel.setFrame(EmojiPopoverPlacement.frame(size: size, anchor: anchor, screen: visible), display: true)
    }

    func close() {
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    /// VoiceOver's focus stays in the text, so say what Enter would insert.
    private func announceSelection(in window: NSWindow) {
        guard list.matches.indices.contains(list.selectedIndex) else { return }
        let match = list.matches[list.selectedIndex]
        NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
            .announcement: "\(match.emoji) \(match.shortcode), \(list.selectedIndex + 1) of \(list.matches.count)",
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    private static func roundedMask(radius: CGFloat) -> NSImage {
        let side = 2 * radius + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }

    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    /// The panel is never key, so the first click has to count.
    private final class HostingView: NSHostingView<EmojiList> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
}

struct EmojiList: View {
    @MainActor @Observable
    final class Model {
        var matches: [EmojiMatch] = []
        var selectedIndex = 0
        @ObservationIgnored let onPick: (Int) -> Void

        init(onPick: @escaping (Int) -> Void) {
            self.onPick = onPick
        }
    }

    static let width: CGFloat = 260
    static let rowHeight: CGFloat = 26
    static let padding: CGFloat = 5
    static let cornerRadius: CGFloat = 8
    static let maximumVisibleRows = 8

    static func size(rows: Int) -> NSSize {
        NSSize(width: width, height: CGFloat(min(rows, maximumVisibleRows)) * rowHeight + 2 * padding)
    }

    let model: Model

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(model.matches.enumerated()), id: \.offset) { index, match in
                        row(match, isSelected: index == model.selectedIndex)
                            .onTapGesture { model.onPick(index) }
                    }
                }
            }
            .scrollIndicators(.never)
            .onChange(of: model.selectedIndex) { _, index in proxy.scrollTo(index) }
            .onChange(of: model.matches) { proxy.scrollTo(model.selectedIndex) }
        }
        .padding(Self.padding)
        .background {
            RoundedRectangle(cornerRadius: Self.cornerRadius)
                .fill(Color(nsColor: Palette.panel))
                .strokeBorder(Color(nsColor: Palette.line))
        }
    }

    private func row(_ match: EmojiMatch, isSelected: Bool) -> some View {
        HStack(spacing: 8) {
            Text(match.emoji).font(.system(size: 16))
            Text(":\(match.shortcode):")
                .font(.system(size: 13))
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(Color(nsColor: isSelected ? .alternateSelectedControlTextColor : Palette.text))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(height: Self.rowHeight)
        .background(
            isSelected ? Color(nsColor: .selectedContentBackgroundColor) : .clear,
            in: RoundedRectangle(cornerRadius: 5)
        )
        .contentShape(Rectangle())
    }
}
