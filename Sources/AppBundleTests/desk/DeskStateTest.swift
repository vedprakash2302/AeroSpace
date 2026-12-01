@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct DeskStateTest {
    private func state(_ monitors: [String: ([String], String)]) -> DeskState {
        DeskState(monitors: monitors.mapValues { DeskMonitorState(workspaces: $0.0, visibleWorkspace: $0.1) })
    }

    @Test func testRedockMovesWorkspacesBackAndShowsRememberedOnes() {
        let saved = state(["laptop": (["a", "b"], "b"), "dell": (["c", "d"], "d")])
        // After undocking, everything was moved to the laptop. The Dell is back with a stub workspace
        let current = state(["laptop": (["a", "b", "c", "d"], "a"), "dell": (["e"], "e")])
        let plan = planDeskRestore(saved: saved, current: current, focusedWorkspace: "a", isValidAssignment: { _, _ in true })
        assertEquals(plan.bindings, [.init(workspace: "c", monitor: "dell"), .init(workspace: "d", monitor: "dell")])
        // "a" is focused, so the laptop keeps showing it
        assertEquals(plan.visibleWorkspaces, ["dell": "d"])
    }

    @Test func testFocusedWorkspaceIsNeverHidden() {
        let saved = state(["laptop": (["a", "b"], "b"), "dell": (["c", "d"], "c")])
        let current = state(["laptop": (["a", "b", "c", "d"], "d"), "dell": (["e"], "e")])
        let plan = planDeskRestore(saved: saved, current: current, focusedWorkspace: "d", isValidAssignment: { _, _ in true })
        assertEquals(plan.bindings, [.init(workspace: "c", monitor: "dell"), .init(workspace: "d", monitor: "dell")])
        // "d" follows its monitor and stays visible there, instead of the remembered "c"
        assertEquals(plan.visibleWorkspaces, ["dell": "d", "laptop": "b"])
    }

    @Test func testConfigForceAssignmentWinsOverMemory() {
        let saved = state(["laptop": (["a"], "a"), "dell": (["b", "c"], "c")])
        let current = state(["laptop": (["a", "b", "c"], "a"), "dell": (["e"], "e")])
        let plan = planDeskRestore(saved: saved, current: current, focusedWorkspace: "a", isValidAssignment: { workspace, monitor in
            !(workspace == "c" && monitor == "dell")
        })
        assertEquals(plan.bindings, [.init(workspace: "b", monitor: "dell")])
        // "c" can't be on the Dell, so it can't be shown there either
        assertEquals(plan.visibleWorkspaces, [:])
    }

    @Test func testWorkspacesThatNoLongerExistAreSkipped() {
        let saved = state(["laptop": (["a", "gone"], "gone"), "dell": (["also-gone"], "also-gone")])
        let current = state(["laptop": (["a"], "a"), "dell": (["e"], "e")])
        let plan = planDeskRestore(saved: saved, current: current, focusedWorkspace: "a", isValidAssignment: { _, _ in true })
        assertEquals(plan, DeskRestorePlan())
    }

    @Test func testSingleMonitorKeepsShowingFocusedWorkspace() {
        let saved = state(["laptop": (["a", "b", "c"], "b")])
        let current = state(["laptop": (["a", "b", "c"], "c")])
        let plan = planDeskRestore(saved: saved, current: current, focusedWorkspace: "a", isValidAssignment: { _, _ in true })
        // "a" is focused, it's on the laptop, so the laptop keeps showing "a"
        assertEquals(plan.visibleWorkspaces, ["laptop": "a"])
        let plan2 = planDeskRestore(saved: saved, current: state(["laptop": (["a", "b", "c"], "a")]), focusedWorkspace: "a", isValidAssignment: { _, _ in true })
        assertEquals(plan2, DeskRestorePlan())
    }

    @Test func testDeskKeyDoesntDependOnOrder() {
        assertEquals(deskKey(displayIds: ["b", "a"]), deskKey(displayIds: ["a", "b"]))
        #expect(deskKey(displayIds: ["a"]) != deskKey(displayIds: ["a", "b"]))
    }

    @Test func testRelativeRectRoundTripAcrossResolutions() {
        let monitor = Rect(topLeftX: 1728, topLeftY: 25, width: 2560, height: 1400)
        let window = Rect(topLeftX: 1728 + 640, topLeftY: 25 + 350, width: 1280, height: 700)
        let relative = RelativeRect(window, in: monitor)
        assertEquals(relative, RelativeRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        let back = relative.toAbsolute(in: monitor)
        assertEquals(back.topLeftCorner, window.topLeftCorner)
        assertEquals(back.size, window.size)
    }

    @Test func testClampOffscreenWindow() {
        let screen = Rect(topLeftX: 0, topLeftY: 25, width: 1728, height: 1092)
        // Fully visible: untouched
        #expect(clampedIntoContainerIfOffscreen(Rect(topLeftX: 100, topLeftY: 100, width: 800, height: 600), screen) == nil)
        // Left over from a disconnected display on the right
        let offscreen = clampedIntoContainerIfOffscreen(Rect(topLeftX: 2500, topLeftY: 300, width: 800, height: 600), screen)
        assertEquals(offscreen?.topLeftCorner, Point(x: 1728 - 800, y: 300))
        assertEquals(offscreen?.size, CGSize(width: 800, height: 600))
        // Bigger than the laptop screen
        let oversized = clampedIntoContainerIfOffscreen(Rect(topLeftX: 0, topLeftY: 25, width: 2560, height: 1415), screen)
        assertEquals(oversized?.topLeftCorner, Point(x: 0, y: 25))
        assertEquals(oversized?.size, CGSize(width: 1728, height: 1092))
    }

    @Test func testMergeFloatingWindowsKeepsUnobservedAliveWindowsOnly() {
        let rect = RelativeRect(x: 0, y: 0, width: 0.5, height: 0.5)
        let old = DeskFloatingWindow(monitor: "dell", workspace: "1", rect: rect)
        let new = DeskFloatingWindow(monitor: "dell", workspace: "2", rect: rect)
        let merged = mergeDeskFloatingWindows(
            observed: ["seen": new],
            previous: ["seen": old, "unobserved": old, "closed": old],
            aliveUnobservedKeys: ["unobserved"],
        )
        assertEquals(merged, ["seen": new, "unobserved": old])
    }
}
