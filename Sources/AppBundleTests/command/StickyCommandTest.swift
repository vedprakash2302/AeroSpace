@testable import AppBundle
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct StickyCommandTest {
    init() { setUpWorkspacesForTests() }

    @Test func testStickyOnMakesTilingWindowFloating() async {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        assertEquals(window.focusWindow(), true)

        await parseCommand("sticky on").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(window.isSticky)
        #expect(window.isFloating)

        await parseCommand("sticky").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(!window.isSticky)
        #expect(window.isFloating) // Turning sticky off doesn't tile the window back
    }

    @Test func testStickyWindowFollowsVisibleWorkspaceWithoutStealingMru() {
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let sticky = TestWindow.new(id: 1, parent: workspaceA.floatingWindowsContainer)
        sticky.isSticky = true
        let windowB = TestWindow.new(id: 2, parent: workspaceB.rootTilingContainer)
        assertEquals(sticky.focusWindow(), true)

        assertEquals(windowB.focusWindow(), true) // Switch to workspace b
        moveStickyWindowsToVisibleWorkspaces()

        assertEquals(sticky.nodeWorkspace, workspaceB)
        #expect(sticky.isFloating)
        assertEquals(workspaceB.mostRecentWindowRecursive, windowB)
        assertEquals(globalFocus.windowOrNil, windowB)
    }

    @Test func testNonStickyFloatingWindowStaysOnItsWorkspace() {
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let floating = TestWindow.new(id: 1, parent: workspaceA.floatingWindowsContainer)
        assertEquals(floating.focusWindow(), true)
        assertEquals(TestWindow.new(id: 2, parent: workspaceB.rootTilingContainer).focusWindow(), true)
        moveStickyWindowsToVisibleWorkspaces()
        assertEquals(floating.nodeWorkspace, workspaceA)
    }

    @Test func testParse() {
        #expect(parseCommand("sticky --fail-if-noop").errorOrNil == "--fail-if-noop requires 'on' or 'off' argument")
        #expect(parseCommand("sticky on --fail-if-noop").errorOrNil == nil)
    }
}
