@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct ResizeLimitsTest {
    init() { setUpWorkspacesForTests() }

    private let noGaps = ResolvedGaps.Inner(vertical: 0, horizontal: 0)

    @Test func testAnEdgeStopsWhereTheWindowsBeyondItGetTheirMinimum() async throws {
        let workspace = Workspace.get(byName: name)
        var window1: TestWindow!
        var window2: TestWindow!
        var window3: TestWindow!
        workspace.rootTilingContainer.apply {
            window1 = TestWindow.new(id: 1, parent: $0)
            window2 = TestWindow.new(id: 2, parent: $0)
            window3 = TestWindow.new(id: 3, parent: $0)
        }
        window2.learnedMinimumSize = CGSize(width: 800, height: 0)
        window3.learnedMinimumSize = CGSize(width: 300, height: 0)
        try await workspace.layoutWorkspace()

        let limits1 = try #require(window1.edgeLimits(innerGaps: noGaps))
        assertEquals(limits1.right, 1920 - 800 - 300)
        assertEquals(limits1.left, 0) // The edge of the screen
        let limits3 = try #require(window3.edgeLimits(innerGaps: noGaps))
        assertEquals(limits3.left, 800) // Window 1 has no minimum
        assertEquals(limits3.right, 1920)
    }

    @Test func testANestedContainerKeepsTheMinimumOfItsWindows() async throws {
        let workspace = Workspace.get(byName: name)
        var window1: TestWindow!
        var window2: TestWindow!
        var window3: TestWindow!
        workspace.rootTilingContainer.apply {
            window1 = TestWindow.new(id: 1, parent: $0)
            TilingContainer.newVTiles(parent: $0, adaptiveWeight: 1).apply {
                window2 = TestWindow.new(id: 2, parent: $0)
                window3 = TestWindow.new(id: 3, parent: $0)
            }
        }
        window3.learnedMinimumSize = CGSize(width: 1500, height: 400)
        try await workspace.layoutWorkspace()

        assertEquals(window1.edgeLimits(innerGaps: noGaps)?.right, 1920 - 1500)
        let limits2 = try #require(window2.edgeLimits(innerGaps: noGaps))
        assertEquals(limits2.left, 0)
        assertEquals(limits2.bottom, 1079 - 400) // The layout leaves the last point of the screen's height
        assertEquals(limits2.top, 0)
    }

    // Teams and Outlook side by side on the Dell. Outlook needs 1045 points
    private let teams = ResizableTile(
        windowNumber: 7697,
        rect: Rect(topLeftX: 28, topLeftY: 46, width: 1460, height: 1617),
        limits: EdgeLimits(left: 28, right: 1903, top: 46, bottom: 1663),
    )
    private let outlook = ResizableTile(
        windowNumber: 2573,
        rect: Rect(topLeftX: 1520, topLeftY: 46, width: 1460, height: 1617),
        limits: EdgeLimits(left: 60, right: 2980, top: 46, bottom: 1663),
    )

    @Test func testPressingOnAnEdgeSetsTheLimitAtOnce() {
        let tiles = [teams, outlook]
        // In the gap, one point right of Teams' edge: the cursor stops one point right of the limit
        assertEquals(grabbedEdge(at: CGPoint(x: 1489, y: 800), tiles: tiles, windowUnderPoint: { nil }), EdgeGrab(windowNumber: 7697, clamp: CursorClamp(maxX: 1904)))
        // Just inside Teams
        assertEquals(grabbedEdge(at: CGPoint(x: 1487, y: 800), tiles: tiles, windowUnderPoint: { 7697 }), EdgeGrab(windowNumber: 7697, clamp: CursorClamp(maxX: 1902)))
        // Outlook's left edge
        assertEquals(grabbedEdge(at: CGPoint(x: 1518, y: 800), tiles: tiles, windowUnderPoint: { nil }), EdgeGrab(windowNumber: 2573, clamp: CursorClamp(minX: 58)))
        // The bottom right corner of Teams: it can't grow below the screen either
        assertEquals(
            grabbedEdge(at: CGPoint(x: 1490, y: 1665), tiles: tiles, windowUnderPoint: { nil }),
            EdgeGrab(windowNumber: 7697, clamp: CursorClamp(maxX: 1905, maxY: 1665)),
        )
    }

    @Test func testPressingElsewhereSetsNoLimit() {
        let tiles = [teams, outlook]
        // Teams' content, near its edge
        assertEquals(grabbedEdge(at: CGPoint(x: 1480, y: 800), tiles: tiles, windowUnderPoint: { 7697 }), nil)
        // A floating window, a menu or a notification on top of the gap
        assertEquals(grabbedEdge(at: CGPoint(x: 1489, y: 800), tiles: tiles, windowUnderPoint: { 99 }), nil)
        assertEquals(grabbedEdge(at: CGPoint(x: 1489, y: 800), tiles: tiles, windowUnderPoint: { 0 }), nil)
        // Another window on top of Teams' edge
        assertEquals(grabbedEdge(at: CGPoint(x: 1487, y: 800), tiles: tiles, windowUnderPoint: { 99 }), nil)
        assertEquals(grabbedEdge(at: CGPoint(x: 700, y: 800), tiles: tiles, windowUnderPoint: { 7697 }), nil)
        // Away from the edges, the window list isn't asked for
        var asked = false
        _ = grabbedEdge(at: CGPoint(x: 700, y: 800), tiles: tiles) {
            asked = true
            return 7697
        }
        #expect(!asked)
    }

    @Test func testTheDraggedEdgeIsTheOneThatMoves() {
        let start = Rect(topLeftX: 0, topLeftY: 0, width: 960, height: 1080)
        let limits = EdgeLimits(left: 0, right: 1400, top: 0, bottom: 1080)
        let wider = Rect(topLeftX: 0, topLeftY: 0, width: 1000, height: 1080)
        let mouseDown = CGPoint(x: 962, y: 500)
        assertEquals(updatedClamp(CursorClamp(), limits: limits, start: start, current: wider, mouseDown: mouseDown), CursorClamp(maxX: 1402))
        // The other axis keeps what was set when the mouse went down, e.g. for a corner
        assertEquals(
            updatedClamp(CursorClamp(maxY: 1082), limits: limits, start: start, current: wider, mouseDown: mouseDown),
            CursorClamp(maxX: 1402, maxY: 1082),
        )
        // Moved, not resized
        let moved = Rect(topLeftX: 40, topLeftY: 0, width: 960, height: 1080)
        assertEquals(updatedClamp(CursorClamp(maxX: 1402), limits: limits, start: start, current: moved, mouseDown: mouseDown), CursorClamp())
        // The left edge
        let fromLeft = Rect(topLeftX: -40, topLeftY: 0, width: 1000, height: 1080)
        let limitsLeft = EdgeLimits(left: -500, right: 1400, top: 0, bottom: 1080)
        assertEquals(
            updatedClamp(CursorClamp(), limits: limitsLeft, start: start, current: fromLeft, mouseDown: CGPoint(x: 1, y: 500)),
            CursorClamp(minX: -499),
        )
    }

    @Test func testAWindowBeyondItsLimitIsNotMadeSmaller() {
        let start = Rect(topLeftX: 0, topLeftY: 0, width: 960, height: 1080)
        let limits = EdgeLimits(left: 0, right: 900, top: 0, bottom: 1080)
        let wider = Rect(topLeftX: 0, topLeftY: 0, width: 970, height: 1080)
        let clamp = updatedClamp(CursorClamp(), limits: limits, start: start, current: wider, mouseDown: CGPoint(x: 961, y: 500))
        assertEquals(clamp, CursorClamp(maxX: 961))
        assertEquals(clamp.apply(CGPoint(x: 1200, y: 500)), CGPoint(x: 961, y: 500))
        assertEquals(clamp.apply(CGPoint(x: 700, y: 500)), CGPoint(x: 700, y: 500))
    }
}
