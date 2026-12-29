import Foundation
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

@MainActor
@Suite struct SidebarStateTests {
    private let domain = SettingsDomain()

    @Test func theWidthSurvivesARelaunch() {
        let sidebar = SidebarState(defaults: domain.defaults)
        #expect(sidebar.width == 210)
        sidebar.resize(to: 250.4)
        #expect(sidebar.width == 250)
        #expect(SidebarState(defaults: domain.defaults).width == 250)
    }

    @Test func keepsTheWidthInRange() {
        domain.defaults.set(9000.0, forKey: "sidebarWidth")
        let sidebar = SidebarState(defaults: domain.defaults)
        #expect(sidebar.width == 340)
        sidebar.resize(to: 10)
        #expect(sidebar.width == 170)
        sidebar.resize(to: .nan)
        #expect(sidebar.width == 210)
    }

    @Test func draggingFarToTheLeftHidesItAndBackShowsIt() {
        let sidebar = SidebarState(defaults: domain.defaults)
        sidebar.dragEdge(to: 300, limit: 260)
        #expect(sidebar.width == 260)
        sidebar.dragEdge(to: 100, limit: 260)
        #expect(sidebar.isShown)
        #expect(sidebar.width == 170)
        sidebar.dragEdge(to: 80, limit: 260)
        #expect(!sidebar.isShown)
        #expect(sidebar.width == 170)
        sidebar.dragEdge(to: 200, limit: 260)
        #expect(sidebar.isShown)
        #expect(sidebar.width == 200)
    }
}
