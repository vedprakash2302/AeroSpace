@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct ClosedTilesTest {
    init() { setUpWorkspacesForTests() }

    @Test func testRestartedAppComesBackToItsTile() async {
        let root = Workspace.get(byName: name).rootTilingContainer
        let closing = TestWindow.new(id: 1, parent: root, adaptiveWeight: 1000, app: .other)
        TestWindow.new(id: 2, parent: root, adaptiveWeight: 2000)
        close(closing)
        assertEquals(root.layoutDescription, .h_tiles([.window(2)]))

        // A new window comes at the end, e.g. by `move-node-to-workspace`
        let reopened = TestWindow.new(id: 3, parent: root, app: .other)
        await runOnWindowDetected(ifConventional: reopened)

        assertEquals(root.layoutDescription, .h_tiles([.window(3), .window(2)]))
        let weights = root.children.map { $0.getWeight(.h) }
        assertTrue(abs(weights[0] / weights.reduce(0, +) - 1.0 / 3) < 0.001)
        assertTrue(closedTiles.isEmpty)
    }

    @Test func testOtherWorkspace() async {
        let a = Workspace.get(byName: "a").rootTilingContainer
        let b = Workspace.get(byName: "b").rootTilingContainer
        let closing = TestWindow.new(id: 1, parent: a, app: .other)
        TestWindow.new(id: 2, parent: a)
        TestWindow.new(id: 3, parent: b)
        close(closing)

        let reopened = TestWindow.new(id: 4, parent: b, app: .other)
        await runOnWindowDetected(ifConventional: reopened)

        // It stays where the rules put it
        assertEquals(a.layoutDescription, .h_tiles([.window(2)]))
        assertEquals(b.layoutDescription, .h_tiles([.window(3), .window(4)]))
    }

    @Test func testAppWithAnotherTiledWindow() {
        let root = Workspace.get(byName: name).rootTilingContainer
        let closing = TestWindow.new(id: 1, parent: root, app: .other)
        TestWindow.new(id: 2, parent: root)
        TestWindow.new(id: 3, parent: root, app: .other)
        close(closing)
        assertTrue(closedTiles.isEmpty)
    }

    @Test func testLastWindowOfTheAppCounts() async {
        let root = Workspace.get(byName: name).rootTilingContainer
        let first = TestWindow.new(id: 1, parent: root, app: .other)
        TestWindow.new(id: 2, parent: root)
        let last = TestWindow.new(id: 3, parent: root, app: .other)
        // An app quits: its windows close one by one
        close(first)
        close(last)

        TestWindow.new(id: 5, parent: root)
        let reopened = TestWindow.new(id: 4, parent: root, app: .other)
        await runOnWindowDetected(ifConventional: reopened)

        assertEquals(root.layoutDescription, .h_tiles([.window(2), .window(4), .window(5)]))
    }

    @Test func testFloatingWindowDoesNotCount() {
        let workspace = Workspace.get(byName: name)
        TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        close(TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .other))
        assertTrue(closedTiles.isEmpty)
    }

    @Test func testOnlyTheFirstNewWindowComesBack() async {
        let root = Workspace.get(byName: name).rootTilingContainer
        let closing = TestWindow.new(id: 1, parent: root, app: .other)
        TestWindow.new(id: 2, parent: root)
        close(closing)

        let reopened = TestWindow.new(id: 3, parent: root, app: .other)
        await runOnWindowDetected(ifConventional: reopened)
        assertEquals(root.layoutDescription, .h_tiles([.window(3), .window(2)]))

        // The app has a tiled window again. Another one is an extra window, and nothing is remembered for it
        let extra = TestWindow.new(id: 4, parent: root, app: .other)
        returnToTileOfClosedWindow(extra)
        assertEquals(root.layoutDescription, .h_tiles([.window(3), .window(2), .window(4)]))
    }
}

/// What refresh() and MacWindow.garbageCollect do
@MainActor
private func close(_ window: Window) {
    window.lifeStatus = .dead
    rememberTileOfClosedWindow(window)
    window.unbindFromParent()
}
