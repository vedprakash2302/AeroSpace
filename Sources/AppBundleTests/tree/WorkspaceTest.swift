@testable import AppBundle
import Testing

@MainActor
@Suite(.serializedGlobally)
struct WorkspaceTest {
    init() { setUpWorkspacesForTests() }

    @Test func testGarbageCollectedWorkspaceIsUnbound() {
        let garbage = Workspace.get(byName: "a")
        Workspace.garbageCollectUnusedWorkspaces()
        #expect(garbage.parent == nil)
        #expect(Workspace.get(byName: "a") !== garbage)
    }

    @Test func testGarbageCollectAndForceAssignDontDuplicateWorkspaces() {
        config.workspaceToMonitorForceAssignment = ["a": [.main]]
        for _ in 1 ... 3 {
            Workspace.garbageCollectUnusedWorkspaces()
            Workspace.forceAssignWorkspaces()
        }
        let container = mainMonitorInfo.toMonitorOrRearrangeMonitors().getWorkspacesContainerOrCreate()
        #expect(container.children.filterIsInstance(of: Workspace.self).count { $0.name == "a" } == 1)
    }

    @Test func testHiddenPopupIsntOnItsWorkspaceForTheUser() {
        config.scratchpads["notes"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 50, heightPercent: 50)
        let focused = Workspace.get(byName: "a")
        #expect(TestWindow.new(id: 1, parent: focused.rootTilingContainer, app: .other).focusWindow())
        let lastShownOn = Workspace.get(byName: "b")
        let popup = TestWindow.new(id: 2, parent: lastShownOn.macOsNativeHiddenAppsWindowsContainer)
        #expect(lastShownOn.isEmptyForUser)
        #expect(lastShownOn.windowsForUser.isEmpty)
        assertNil(lastShownOn.toLiveFocus().windowOrNil)

        // The workspace keeps the window
        Workspace.garbageCollectUnusedWorkspaces()
        #expect(lastShownOn.parent != nil)
        #expect(popup.parent === lastShownOn.macOsNativeHiddenAppsWindowsContainer)
    }

    @Test func testWorkspaceFocusSkipsHiddenPopupInFloatingContainer() {
        config.scratchpads["whatsapp"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 50, heightPercent: 50)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        _ = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .other).focusWindow()

        // Under automatically-unhide-macos-hidden-apps = true, a hidden pop-up stays in floatingWindowsContainer
        let hiddenPopup = TestWindow.new(id: 2, parent: workspaceB.floatingWindowsContainer, app: .shared)
        TestApp.shared.isAppHidden = true
        #expect(hiddenPopup.isHiddenPopup)
        #expect(workspaceB.isEmptyForUser)

        // Switching to a workspace whose only window is a hidden pop-up must treat it as empty, never focusing the pop-up
        #expect(workspaceB.focusWorkspace())
        assertEquals(globalFocus.workspace, workspaceB)
        assertNil(globalFocus.windowOrNil)

        // If the workspace also has a normal window, focusing the workspace picks the normal window even if the hidden
        // pop-up was the most recently used child
        let normal = TestWindow.new(id: 3, parent: workspaceB.rootTilingContainer, app: .other)
        hiddenPopup.markAsMostRecentChild()
        assertEquals(workspaceB.toLiveFocus().windowOrNil, normal)
    }

    @Test func testHidingCurrentlyFocusedPopupClearsImplicitGlobalFocus() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceB = Workspace.get(byName: "b")
        let popup = TestWindow.new(id: 1, parent: workspaceB.floatingWindowsContainer, app: .shared)
        #expect(popup.focusWindow())
        assertEquals(globalFocus.windowOrNil, popup)

        // Hide the currently focused pop-up without changing _focus (e.g. Cmd+H while macOS falls back to windowless Finder)
        TestApp.shared.isAppHidden = true
        updateFocusCache(nil)
        assertEquals(globalFocus.workspace, workspaceB)
        assertNil(globalFocus.windowOrNil)

        // Untargeted `close` must report empty workspace rather than closing the hidden pop-up
        let closeResult = await parseCommand("close").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(closeResult.exitCode, .fail)
        #expect(popup.parent === workspaceB.floatingWindowsContainer)

        // If another window is on the same workspace, implicit globalFocus falls back to it once the pop-up hides
        let normal = TestWindow.new(id: 2, parent: workspaceB.rootTilingContainer, app: .other)
        assertEquals(globalFocus.windowOrNil, normal)
    }

    @Test func testHiddenManuallyTiledPopupIsSkippedByImplicitFocusAndClose() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceB = Workspace.get(byName: "b")
        // User ran `layout tiling` on the scratchpad, then dismissed it with automatically-unhide-macos-hidden-apps = true
        let tiledPopup = TestWindow.new(id: 1, parent: workspaceB.rootTilingContainer, app: .shared)
        #expect(tiledPopup.focusWindow())
        assertEquals(globalFocus.windowOrNil, tiledPopup)

        TestApp.shared.isAppHidden = true
        #expect(tiledPopup.isHiddenPopup)
        #expect(workspaceB.isEmptyForUser)
        assertNil(workspaceB.toLiveFocus().windowOrNil)
        assertNil(globalFocus.windowOrNil)

        let next = updateFocusAfterDismissingPopup(workspace: workspaceB, dismissedPid: TestApp.shared.pid, wasActive: true)
        defer { clearSuppressedFallbackAfterPopupHide() }
        assertNil(next.windowOrNil)

        let closeResult = await parseCommand("close").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(closeResult.exitCode, .fail)
        #expect(tiledPopup.parent === workspaceB.rootTilingContainer)
    }

    @Test func testHiddenWindowOfAnotherAppIsOnItsWorkspace() {
        let workspace = Workspace.get(byName: "b")
        TestWindow.new(id: 2, parent: workspace.macOsNativeHiddenAppsWindowsContainer) // Not a pop-up
        #expect(!workspace.isEmptyForUser)
    }

    @Test func testUpdateTrayTextAfterGarbageCollection() {
        _ = Workspace.get(byName: "a")
        Workspace.garbageCollectUnusedWorkspaces()
        #expect(Workspace.get(byName: "a").focusWorkspace())
        updateTrayText()
        #expect(mainMonitorInfo.visibleWorkspace === globalFocus.workspace)
    }
}
