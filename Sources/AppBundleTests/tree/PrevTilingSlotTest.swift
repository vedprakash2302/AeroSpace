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
        // The same part of the space: 3 of 5
        let weights = root.children.map { $0.getWeight(.h) }
        assertEquals(weights[1] / weights.reduce(0, +), 0.6)
        assertEquals(window2.layoutReason, .standard)
        #expect(window2.prevTilingSlot == nil)
    }

    @Test func testComingBackRepeatedlyKeepsTheSameSize() async throws {
        let workspace = Workspace.get(byName: name)
        var window2: Window!
        let root = workspace.rootTilingContainer.apply {
            TestWindow.new(id: 1, parent: $0, adaptiveWeight: 1476)
            window2 = TestWindow.new(id: 2, parent: $0, adaptiveWeight: 1476)
        }
        for _ in 1 ... 3 {
            enterMacOsNativeUnconventionalState(window: window2, container: workspace.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER)
            root.children[0].setWeight(.h, 2952) // The layout gives window 1 the whole width meanwhile
            try await exitMacOsNativeUnconventionalState(window: window2, prevParentKind: .tilingContainer, workspace: workspace, .nonCancellable)
            assertEquals(root.children.map { $0.getWeight(.h) }, [1476, 1476])
        }
    }

    @Test func testHidingAndShowingAnAppPutsItsWindowsBack() async throws {
        let workspace = Workspace.get(byName: name)
        var floating: Window!
        let root = workspace.rootTilingContainer.apply {
            TestWindow.new(id: 1, parent: $0, adaptiveWeight: 1000)
            TestWindow.new(id: 2, parent: $0, adaptiveWeight: 2000)
        }
        floating = TestWindow.new(id: 3, parent: workspace.floatingWindowsContainer)

        try await syncWindowsOfApp(pid: TestApp.shared.pid, isHidden: true)
        assertEquals(root.layoutDescription, .h_tiles([]))
        assertEquals(workspace.macOsNativeHiddenAppsWindowsContainer.children.count, 3)

        try await syncWindowsOfApp(pid: TestApp.shared.pid, isHidden: false)
        assertEquals(root.layoutDescription, .h_tiles([.window(1), .window(2)]))
        let weights = root.children.map { $0.getWeight(.h) }
        #expect(abs(weights[1] / weights.reduce(0, +) - 2.0 / 3) < 1e-9)
        #expect(floating.parent === workspace.floatingWindowsContainer)
        assertEquals(workspace.macOsNativeHiddenAppsWindowsContainer.children.count, 0)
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
        // Split 1 to 2 again, as before
        let container = window3.parent as! TilingContainer
        assertEquals(window3.getWeight(.v) / container.children.sumOfDouble { $0.getWeight(.v) }, 2.0 / 3)
        assertEquals(container.getWeight(.h), 2)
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

    @Test func testMinimizedWindowComesBackToItsWorkspace() async throws {
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer)
        let window2 = TestWindow.new(id: 2, parent: workspaceA.rootTilingContainer)
        let window3 = TestWindow.new(id: 3, parent: workspaceB.rootTilingContainer)
        _ = window3.focusWindow()

        // Minimized on workspace a, e.g. by the app, while the user is on workspace b
        enterMacOsNativeUnconventionalState(window: window2, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        assertEquals(workspaceA.rootTilingContainer.layoutDescription, .h_tiles([.window(1)]))
        // macOS tells that it isn't minimized anymore. See: normalizeLayoutReason
        assertEquals(workspaceAfterMinimized(window2), workspaceA)
        try await exitMacOsNativeUnconventionalState(window: window2, prevParentKind: .tilingContainer, workspace: workspaceAfterMinimized(window2), .nonCancellable)
        assertEquals(workspaceA.rootTilingContainer.layoutDescription, .h_tiles([.window(1), .window(2)]))
        assertEquals(workspaceB.rootTilingContainer.layoutDescription, .h_tiles([.window(3)]))
        #expect(window2.workspaceBeforeMinimized == nil)
    }

    @Test func testMinimizedWindowComesBackToItsWorkspaceAlsoOnceItWasRemoved() async throws {
        let mail = Workspace.get(byName: "mail")
        let window = TestWindow.new(id: 1, parent: mail.rootTilingContainer)
        enterMacOsNativeUnconventionalState(window: window, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        _ = Workspace.get(byName: name).focusWorkspace()
        Workspace.garbageCollectUnusedWorkspaces() // Empty now
        let workspace = workspaceAfterMinimized(window)
        assertEquals(workspace.name, "mail")
        try await exitMacOsNativeUnconventionalState(window: window, prevParentKind: .tilingContainer, workspace: workspace, .nonCancellable)
        assertEquals(window.nodeWorkspace?.name, "mail")
    }

    @Test func testMinimizedPinnedWindowComesBackToTheWorkspaceItsMonitorShows() async throws {
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let pinned = TestWindow.new(id: 1, parent: workspaceA.floatingWindowsContainer)
        pinned.isSticky = true
        enterMacOsNativeUnconventionalState(window: pinned, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        _ = workspaceB.focusWorkspace() // The test monitor shows workspace b now
        assertEquals(workspaceAfterMinimized(pinned), workspaceB)
    }

    @Test func testPinnedWindowMinimizedByTheCommandStaysPinned() async throws {
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let pinned = TestWindow.new(id: 1, parent: workspaceA.floatingWindowsContainer)
        pinned.isSticky = true
        // What macos-native-minimize command does
        enterMacOsNativeUnconventionalState(window: pinned, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        guard case .macos(let prevParentKind) = pinned.layoutReason else { Issue.record("Not minimized"); return }
        try await exitMacOsNativeUnconventionalState(window: pinned, prevParentKind: prevParentKind, workspace: workspaceAfterMinimized(pinned), .nonCancellable)
        #expect(pinned.isFloating)
        // Follows a workspace switch
        _ = workspaceB.focusWorkspace()
        moveStickyWindowsToVisibleWorkspaces()
        assertEquals(pinned.nodeWorkspace, workspaceB)
    }

    @Test func testWindowMovedByMinimizeCommandReturnsToItsSlot() async throws {
        let workspace = Workspace.get(byName: name)
        var window1: Window!
        let root = workspace.rootTilingContainer.apply {
            window1 = TestWindow.new(id: 1, parent: $0, adaptiveWeight: 2)
            TestWindow.new(id: 2, parent: $0)
        }

        // What macos-native-minimize command does
        enterMacOsNativeUnconventionalState(window: window1, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        // What normalizeLayoutReason does once macOS reports the window as minimized: it's in that state already
        enterMacOsNativeUnconventionalState(window: window1, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        assertEquals(window1.layoutReason, .macos(prevParentKind: .tilingContainer))

        try await exitMacOsNativeUnconventionalState(window: window1, prevParentKind: .tilingContainer, workspace: workspace, .nonCancellable)
        assertEquals(root.layoutDescription, .h_tiles([.window(1), .window(2)]))
        assertEquals(window1.getWeight(.h) / root.children.sumOfDouble { $0.getWeight(.h) }, 2.0 / 3)
    }
}
