@testable import AppBundle
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct PrevTilingSlotTest {
    init() { setUpWorkspacesForTests() }

    @Test func testHiddenWindowReturnsToSameIndexAndWeight() async throws {
        let workspace = Workspace.get(byName: name)
        var window2: Window!
        let root = workspace.rootTilingContainer.apply {
            TestWindow.new(id: 1, parent: $0, adaptiveWeight: 1)
            window2 = TestWindow.new(id: 2, parent: $0, adaptiveWeight: 3)
            TestWindow.new(id: 3, parent: $0, adaptiveWeight: 1)
        }
        // Make another window the most recent one, so that default re-insertion would put window 2 elsewhere
        root.children.last!.markAsMostRecentChild()

        enterMacOsNativeUnconventionalState(window: window2, container: workspace.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER)
        assertEquals(root.layoutDescription, .h_tiles([.window(1), .window(3)]))

        try await exitMacOsNativeUnconventionalState(window: window2, prevParentKind: .tilingContainer, workspace: workspace, .nonCancellable)
        assertEquals(root.layoutDescription, .h_tiles([.window(1), .window(2), .window(3)]))
        assertEquals(window2.getWeight(.h), 3)
        assertEquals(window2.layoutReason, .standard)
        #expect(window2.prevTilingSlot == nil)
    }

    @Test func testSplitIsRecreatedAfterFlattening() async throws {
        config.enableNormalizationFlattenContainers = true
        let workspace = Workspace.get(byName: name)
        var window3: Window!
        let root = workspace.rootTilingContainer.apply {
            TestWindow.new(id: 1, parent: $0)
            TilingContainer.newVTiles(parent: $0, adaptiveWeight: 2).apply {
                TestWindow.new(id: 2, parent: $0, adaptiveWeight: 1)
                window3 = TestWindow.new(id: 3, parent: $0, adaptiveWeight: 2)
            }
        }

        enterMacOsNativeUnconventionalState(window: window3, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        workspace.normalizeContainers()
        assertEquals(root.layoutDescription, .h_tiles([.window(1), .window(2)]))

        try await exitMacOsNativeUnconventionalState(window: window3, prevParentKind: .tilingContainer, workspace: workspace, .nonCancellable)
        assertEquals(root.layoutDescription, .h_tiles([.window(1), .v_tiles([.window(2), .window(3)])]))
        assertEquals(window3.getWeight(.v), 2)
        assertEquals((window3.parent as! TilingContainer).getWeight(.h), 2)
    }

    @Test func testFirstChildReturnsBeforeItsNeighbor() async throws {
        config.enableNormalizationFlattenContainers = true
        let workspace = Workspace.get(byName: name)
        var window2: Window!
        let root = workspace.rootTilingContainer.apply {
            TestWindow.new(id: 1, parent: $0)
            TilingContainer.newVTiles(parent: $0, adaptiveWeight: 1).apply {
                window2 = TestWindow.new(id: 2, parent: $0)
                TestWindow.new(id: 3, parent: $0)
            }
        }

        enterMacOsNativeUnconventionalState(window: window2, container: workspace.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER)
        workspace.normalizeContainers()
        try await exitMacOsNativeUnconventionalState(window: window2, prevParentKind: .tilingContainer, workspace: workspace, .nonCancellable)
        assertEquals(root.layoutDescription, .h_tiles([.window(1), .v_tiles([.window(2), .window(3)])]))
    }

    @Test func testFallsBackToDefaultPlacementWhenSlotIsGone() async throws {
        config.enableNormalizationFlattenContainers = true
        let workspace = Workspace.get(byName: name)
        var window3: Window!
        var window4: Window!
        let root = workspace.rootTilingContainer.apply {
            TestWindow.new(id: 1, parent: $0)
            TilingContainer.newVTiles(parent: $0, adaptiveWeight: 1).apply {
                window3 = TestWindow.new(id: 3, parent: $0)
                window4 = TestWindow.new(id: 4, parent: $0)
            }
        }

        enterMacOsNativeUnconventionalState(window: window4, container: workspace.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER)
        window3.unbindFromParent() // The neighbor is closed while window 4 is hidden
        workspace.normalizeContainers()
        try await exitMacOsNativeUnconventionalState(window: window4, prevParentKind: .tilingContainer, workspace: workspace, .nonCancellable)
        assertEquals(root.layoutDescription, .h_tiles([.window(1), .window(4)]))
    }

    @Test func testSlotOnAnotherWorkspaceIsIgnored() async throws {
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        var window2: Window!
        workspaceA.rootTilingContainer.apply {
            TestWindow.new(id: 1, parent: $0)
            window2 = TestWindow.new(id: 2, parent: $0)
        }
        TestWindow.new(id: 3, parent: workspaceB.rootTilingContainer)

        enterMacOsNativeUnconventionalState(window: window2, container: workspaceA.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER)
        try await exitMacOsNativeUnconventionalState(window: window2, prevParentKind: .tilingContainer, workspace: workspaceB, .nonCancellable)
        assertEquals(workspaceA.rootTilingContainer.layoutDescription, .h_tiles([.window(1)]))
        assertEquals(workspaceB.rootTilingContainer.layoutDescription, .h_tiles([.window(3), .window(2)]))
    }

    @Test func testFloatingWindowStaysFloating() async throws {
        let workspace = Workspace.get(byName: name)
        TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        let floating = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer)

        enterMacOsNativeUnconventionalState(window: floating, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        #expect(floating.prevTilingSlot == nil)
        try await exitMacOsNativeUnconventionalState(window: floating, prevParentKind: .floatingWindowsContainer, workspace: workspace, .nonCancellable)
        #expect(floating.isFloating)
        assertEquals(workspace.rootTilingContainer.layoutDescription, .h_tiles([.window(1)]))
    }

    @Test func testWindowMovedByMinimizeCommandReturnsToItsSlot() async throws {
        let workspace = Workspace.get(byName: name)
        var window1: Window!
        let root = workspace.rootTilingContainer.apply {
            window1 = TestWindow.new(id: 1, parent: $0, adaptiveWeight: 2)
            TestWindow.new(id: 2, parent: $0)
        }

        // What macos-native-minimize command does
        window1.prevTilingSlot = PrevTilingSlot(window1)
        window1.bind(to: macosMinimizedWindowsContainer, adaptiveWeight: 1, index: INDEX_BIND_LAST)
        // What normalizeLayoutReason does once macOS reports the window as minimized
        enterMacOsNativeUnconventionalState(window: window1, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        assertEquals(window1.layoutReason, .macos(prevParentKind: .macosMinimizedWindowsContainer))

        try await exitMacOsNativeUnconventionalState(window: window1, prevParentKind: .macosMinimizedWindowsContainer, workspace: workspace, .nonCancellable)
        assertEquals(root.layoutDescription, .h_tiles([.window(1), .window(2)]))
        assertEquals(window1.getWeight(.h), 2)
    }
}
