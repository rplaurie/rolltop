import Foundation
@testable import RolltopNotes
import Testing

@MainActor
@Suite struct FocusModeTests {
    // A window with a sidebar 450 points wide and a title bar 50
    // points high. y goes up.
    private let window = CGRect(x: 0, y: 0, width: 1100, height: 700)
    private let text = CGRect(x: 450, y: 0, width: 650, height: 650)
    private let scheduler = ManualScheduler()
    private let focus: FocusMode

    init() { focus = FocusMode(scheduler: scheduler) }

    private func move(_ x: CGFloat, _ y: CGFloat) {
        focus.pointerMoved(to: CGPoint(x: x, y: y), window: window, text: text)
    }

    @Test func entersAndLeaves() {
        #expect(!focus.hidesChrome)
        #expect(!focus.leave())
        focus.enter()
        #expect(focus.isOn && focus.hidesChrome)
        #expect(focus.leave())
        #expect(!focus.isOn && !focus.hidesChrome)
    }

    @Test func everyEdgeBringsTheChromeBack() {
        for (x, y) in [(2, 300), (1098, 300), (700, 3), (700, 698), (700, 660)] as [(CGFloat, CGFloat)] {
            focus.enter()
            move(700, 300)
            #expect(focus.hidesChrome)
            move(x, y)
            #expect(!focus.hidesChrome, "\(x), \(y)")
            #expect(focus.isOn)
        }
    }

    @Test func theHiddenSidebarIsNotAnEdge() {
        focus.enter()
        move(300, 300)
        #expect(focus.hidesChrome)
    }

    @Test func theChromeStaysWhileThePointerIsInIt() {
        focus.enter()
        move(2, 300)
        move(300, 300)
        scheduler.advance(by: .seconds(60))
        #expect(!focus.hidesChrome)
        move(700, 300)
        #expect(!focus.hidesChrome)
        scheduler.advance(by: FocusMode.lingering)
        #expect(focus.hidesChrome)
    }

    @Test func comingBackInTimeKeepsTheChrome() {
        focus.enter()
        move(2, 300)
        move(700, 300)
        move(300, 300)
        scheduler.advance(by: .seconds(1))
        #expect(!focus.hidesChrome)
    }

    @Test func leavingTheWindowHidesTheChrome() {
        focus.enter()
        move(2, 300)
        move(-5, 300)
        scheduler.advance(by: FocusMode.lingering)
        #expect(focus.hidesChrome)
    }

    @Test func theChromeStaysWhileTheKeyboardIsInIt() {
        focus.enter()
        focus.hasKeyboardInChrome = true
        move(700, 300)
        scheduler.advance(by: .seconds(1))
        #expect(!focus.hidesChrome)
        focus.hasKeyboardInChrome = false
        #expect(focus.hidesChrome)
    }

    @Test func theToolbarButtonHidesTheChromeAtOnce() {
        // On the button, before and after clicking it.
        move(900, 670)
        focus.toggle()
        move(901, 670)
        #expect(focus.hidesChrome)
        // Once the pointer has been away, the edge works as usual.
        move(700, 300)
        #expect(focus.hidesChrome)
        move(900, 670)
        #expect(!focus.hidesChrome)
        focus.toggle()
        #expect(!focus.isOn)
    }

    @Test func enteringHidesTheChromeUnderThePointer() {
        focus.enter()
        move(2, 300)
        move(700, 300)
        focus.leave()
        scheduler.advance(by: .seconds(1))
        focus.enter()
        #expect(focus.hidesChrome)
    }
}
