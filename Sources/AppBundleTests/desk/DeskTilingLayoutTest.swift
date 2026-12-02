@testable import AppBundle
import Common
import Foundation
import Testing

@MainActor
private func testKey(_ window: Window) -> String? { "\(window.windowId)" }

@MainActor
@Suite(.serializedGlobally)
struct DeskTilingLayoutTest {
    init() { setUpWorkspacesForTests() }

    @Test func testEachDeskGetsItsLayoutBack() throws {
        let workspace = Workspace.get(byName: name)
        let root = workspace.rootTilingContainer
        let window1 = TestWindow.new(id: 1, parent: root, adaptiveWeight: 600)
        let nested = TilingContainer.newVTiles(parent: root, adaptiveWeight: 1320, index: INDEX_BIND_LAST)
        let window2 = TestWindow.new(id: 2, parent: nested, adaptiveWeight: 270)
        let window3 = TestWindow.new(id: 3, parent: nested, adaptiveWeight: 810)
        let docked = try #require(deskTilingLayout(of: workspace, key: testKey, away: []))
        assertEquals(docked.children?.map(\.share), [0.313, 0.688])

        // On the laptop: an accordion of all three
        for window in [window1, window2, window3] {
            window.bind(to: root, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        }
        nested.unbindFromParent()
        root.layout = .accordion
        assertEquals(root.layoutDescription, .h_accordion([.window(1), .window(2), .window(3)]))

        restoreTilingLayout(docked, on: workspace, key: testKey, away: [])

        assertEquals(root.layoutDescription, .h_tiles([.window(1), .v_tiles([.window(2), .window(3)])]))
        let weights = root.children.map { $0.getWeight(.h) }
        #expect(abs(weights[0] - 600) < 2 && abs(weights[1] - 1320) < 2, "\(weights)")
        assertEquals(window2.parent!.children.map { $0.getWeight(.v) }, [270, 810])
        #expect(try #require(deskTilingLayout(of: workspace, key: testKey, away: [])).matches(docked))
    }

    @Test func testClosedWindowsAreSkippedAndNewOnesGetATile() throws {
        let workspace = Workspace.get(byName: name)
        let root = workspace.rootTilingContainer
        TestWindow.new(id: 1, parent: root)
        let window2 = TestWindow.new(id: 2, parent: root)
        TestWindow.new(id: 3, parent: root)
        root.layout = .accordion
        let saved = try #require(deskTilingLayout(of: workspace, key: testKey, away: []))

        root.layout = .tiles
        window2.closeAxWindow()
        TestWindow.new(id: 4, parent: root)
        restoreTilingLayout(saved, on: workspace, key: testKey, away: [])

        assertEquals(root.layoutDescription, .h_accordion([.window(1), .window(3), .window(4)]))
    }

    @Test func testTheFocusedWindowStaysTheMostRecent() throws {
        let workspace = Workspace.get(byName: name)
        let root = workspace.rootTilingContainer
        let window1 = TestWindow.new(id: 1, parent: root)
        TestWindow.new(id: 2, parent: root)
        let saved = try #require(deskTilingLayout(of: workspace, key: testKey, away: []))
        root.layout = .accordion
        assertEquals(window1.focusWindow(), true)

        restoreTilingLayout(saved, on: workspace, key: testKey, away: [])

        assertEquals(workspace.mostRecentWindowRecursive?.windowId, 1)
    }

    @Test func testAWindowOfAHiddenAppIsRememberedAtItsSpot() throws {
        let workspace = Workspace.get(byName: name)
        let root = workspace.rootTilingContainer
        TestWindow.new(id: 1, parent: root, adaptiveWeight: 768)
        let window2 = TestWindow.new(id: 2, parent: root, adaptiveWeight: 1152)
        enterMacOsNativeUnconventionalState(window: window2, container: workspace.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER)

        let saved = try #require(deskTilingLayout(of: workspace, key: testKey, away: windowsAwayFromTiling()))

        assertEquals(saved.children?.map(\.window), ["1", "2"])
        assertEquals(saved.children?.map(\.share), [0.4, 0.6])
    }

    @Test func testAWindowOfAHiddenAppComesBackToTheRestoredLayout() async throws {
        let workspace = Workspace.get(byName: name)
        let root = workspace.rootTilingContainer
        TestWindow.new(id: 1, parent: root, adaptiveWeight: 768)
        let window2 = TestWindow.new(id: 2, parent: root, adaptiveWeight: 1152)
        let docked = try #require(deskTilingLayout(of: workspace, key: testKey, away: []))
        // On the laptop it's an accordion, and the app was hidden there
        root.layout = .accordion
        enterMacOsNativeUnconventionalState(window: window2, container: workspace.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER)

        restoreTilingLayout(docked, on: workspace, key: testKey, away: windowsAwayFromTiling())

        assertEquals(root.layoutDescription, .h_tiles([.window(1)]))
        #expect(window2.parent is MacosHiddenAppsWindowsContainer)
        try await exitMacOsNativeUnconventionalState(window: window2, prevParentKind: .tilingContainer, workspace: workspace, .nonCancellable)
        assertEquals(root.layoutDescription, .h_tiles([.window(1), .window(2)]))
        let weights = root.children.map { $0.getWeight(.h) }
        #expect(abs(weights[1] / weights.reduce(0, +) - 0.6) < 0.01, "\(weights)")
    }

    @Test func testMemoryFromBeforeTilingLayoutsDecodes() throws {
        let json = #"{"monitors": {}, "floatingWindows": {}}"#
        let state = try JSONDecoder().decode(DeskState.self, from: Data(json.utf8))
        assertEquals(state.tilingLayouts, nil)
    }
}
