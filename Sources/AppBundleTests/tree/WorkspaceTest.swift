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

    @Test func testHiddenPopupDoesntKeepItsWorkspace() {
        config.scratchpads["notes"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 50, heightPercent: 50)
        let focused = Workspace.get(byName: "a")
        #expect(TestWindow.new(id: 1, parent: focused.rootTilingContainer, app: .other).focusWindow())
        let lastShownOn = Workspace.get(byName: "b")
        let popup = TestWindow.new(id: 2, parent: lastShownOn.macOsNativeHiddenAppsWindowsContainer)
        #expect(lastShownOn.isEmptyForUser)
        #expect(!lastShownOn.isEffectivelyEmpty)
        #expect(lastShownOn.windowsForUser.isEmpty)

        Workspace.garbageCollectUnusedWorkspaces()

        #expect(lastShownOn.parent == nil)
        #expect(popup.parent === focused.macOsNativeHiddenAppsWindowsContainer)
        #expect(!focused.isEmptyForUser)
    }

    @Test func testHiddenWindowOfAnotherAppKeepsItsWorkspace() {
        let focused = Workspace.get(byName: "a")
        #expect(TestWindow.new(id: 1, parent: focused.rootTilingContainer, app: .other).focusWindow())
        let workspace = Workspace.get(byName: "b")
        TestWindow.new(id: 2, parent: workspace.macOsNativeHiddenAppsWindowsContainer) // Not a pop-up

        Workspace.garbageCollectUnusedWorkspaces()

        #expect(workspace.parent != nil)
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
