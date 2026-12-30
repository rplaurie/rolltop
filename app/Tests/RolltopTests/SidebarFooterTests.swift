import AppKit
@testable import Rolltop
@testable import RolltopEditor
@testable import RolltopNotes
@testable import RolltopTestSupport
import SwiftUI
import Testing

/// The row below the sidebar's list, in a window that is off the screen.
@MainActor
@Suite(.serialized) struct SidebarFooterTests {
    private let mac: TestMac

    init() throws { mac = try TestMac() }

    private var syncStatus: SyncStatusView { SyncStatusView(sync: mac.sync, account: mac.flow) }

    private func openMainWindow(focusMode: FocusMode = FocusMode()) async throws -> KeyWindow {
        let window = try await KeyWindow.open(
            MainWindow(
                model: try #require(mac.app.notes),
                settings: AppearanceSettings(defaults: mac.defaults, setAppearance: { _ in }),
                focusMode: focusMode, syncStatus: syncStatus
            ),
            width: 1000, height: 600
        )
        try await settle(window)
        return window
    }

    /// Settings' place in the window: at the right end of the sidebar's bottom row.
    private let cog = NSRect(x: SidebarState.standardWidth - 36, y: 8, width: 28, height: 28)
    /// The rest of that row.
    private let status = NSRect(x: 0, y: 0, width: SidebarState.standardWidth - 36, height: 44)

    /// What the window shows in `rect`.
    private func picture(of rect: NSRect, in window: NSWindow) throws -> Data {
        let view = try #require(window.contentView)
        let place = view.convert(rect, from: nil)
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: place))
        view.cacheDisplay(in: place, to: image)
        return try #require(image.tiffRepresentation)
    }

    /// How many colours there are in `rect`. An empty place has one.
    private func colors(in rect: NSRect, of window: NSWindow) throws -> Int {
        let image = try #require(NSBitmapImageRep(data: picture(of: rect, in: window)))
        var colors: Set<NSColor> = []
        for x in 0..<image.pixelsWide { for y in 0..<image.pixelsHigh { image.colorAt(x: x, y: y).map { _ = colors.insert($0) } } }
        return colors.count
    }

    /// Longer than the sidebar and focus mode take to hide or show.
    private func settle(_ window: KeyWindow) async throws {
        for _ in 0..<4 { try await window.settle() }
    }

    @Test func settingsIsThereWithAndWithoutAnAccount() async throws {
        let window = try await openMainWindow()
        defer { window.close() }
        let button = try picture(of: cog, in: window)
        #expect(try colors(in: cog, of: window) > 1)
        #expect(try colors(in: status, of: window) == 1)

        mac.store.session = session("token")
        await mac.flow.restore()
        try await mac.wait { mac.sync.state == .synced }
        try await settle(window)
        // It didn't move, and the status has the room next to it.
        #expect(try picture(of: cog, in: window) == button)
        #expect(try colors(in: status, of: window) > 1)
    }

    @Test func settingsHidesWithTheSidebar() async throws {
        let window = try await openMainWindow()
        defer { window.close() }
        let button = try picture(of: cog, in: window)
        let model = try #require(mac.app.notes)
        model.sidebar.isShown = false
        try await settle(window)
        #expect(try colors(in: cog, of: window) == 1)
        model.sidebar.isShown = true
        try await settle(window)
        #expect(try picture(of: cog, in: window) == button)
    }

    @Test func settingsHidesInFocusMode() async throws {
        let focusMode = FocusMode()
        let window = try await openMainWindow(focusMode: focusMode)
        defer { window.close() }
        let model = try #require(mac.app.notes)
        model.createNote(in: nil)
        try await settle(window)
        #expect(try colors(in: cog, of: window) > 1)
        focusMode.toggle()
        try await mac.wait { focusMode.hidesChrome }
        try await settle(window)
        #expect(try colors(in: cog, of: window) == 1)
    }

    /// There is no Settings scene in the tests, so this has the button without the row.
    @Test func aClickOpensSettings() async throws {
        var count = 0
        let window = try await KeyWindow.open(SettingsButton { count += 1 }, width: 100, height: 100)
        defer { window.close() }
        let place = NSRect(x: window.middle.x - 14, y: window.middle.y - 14, width: 28, height: 28)
        let before = try picture(of: place, in: window)
        func send(_ type: NSEvent.EventType) async throws {
            window.sendEvent(try #require(NSEvent.mouseEvent(
                with: type, location: window.middle, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
            try await window.settle()
        }
        try await send(.leftMouseDown)
        // It looks pressed at once, and opens Settings when the mouse button goes up.
        #expect(try picture(of: place, in: window) != before)
        #expect(count == 0)
        try await send(.leftMouseUp)
        #expect(count == 1)
    }
}
