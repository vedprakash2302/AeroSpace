@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct FrameStateTest {
    @Test func windowServerCatchesUpWithTheMove() {
        // The job read the window server before it had the window where it was moved
        let state = settled(requested: (Point(x: 28, y: 46), CGSize(width: 1000, height: 800)), applied: rect(3007, 1691, 1000, 800))
        let checked = state.checked(windowServerRect: rect(28, 46, 1000, 800))
        assertEquals(checked?.applied.map(describe), "28,46 1000x800")
    }

    @Test func positionOnlyMoveCatchesUp() {
        // E.g. a window shown from the corner keeps its size
        let state = settled(requested: (Point(x: 28, y: 46), nil), applied: rect(3007, 1691, 1000, 800))
        assertEquals(state.checked(windowServerRect: rect(28, 46, 1000, 800))?.applied.map(describe), "28,46 1000x800")
    }

    @Test func windowStaysWhereTheAppKeptIt() {
        // The app doesn't let the window be that narrow
        let state = settled(requested: (Point(x: 28, y: 46), CGSize(width: 500, height: 800)), applied: rect(28, 46, 700, 800))
        assertEquals(state.checked(windowServerRect: rect(28, 46, 700, 800))?.applied.map(describe), "28,46 700x800")
    }

    @Test func resizeAfterAPositionOnlyMove() {
        let state = settled(requested: (Point(x: 28, y: 46), nil), applied: rect(28, 46, 1000, 800))
        assertNil(state.checked(windowServerRect: rect(28, 46, 1200, 800)))
    }

    @Test func moveAfterASizeOnlyChange() {
        let state = settled(requested: (nil, CGSize(width: 1000, height: 800)), applied: rect(28, 46, 1000, 800))
        assertNil(state.checked(windowServerRect: rect(100, 46, 1000, 800)))
    }

    @Test func jobYetToReport() {
        let state = FrameState(requested: RequestedFrame(topLeft: Point(x: 28, y: 46), size: nil), job: RunLoopJob(.cancellable))
        assertNotNil(state.checked(windowServerRect: rect(500, 500, 1000, 800)))
        assertNil(state.checked(windowServerRect: rect(500, 500, 1000, 800))?.applied)
        assertNotNil(state.checked(windowServerRect: nil))
    }

    @Test func movedOrResizedBySomethingElse() {
        let state = settled(requested: (Point(x: 28, y: 46), CGSize(width: 1000, height: 800)), applied: rect(28, 46, 1000, 800))
        assertNil(state.checked(windowServerRect: rect(300, 46, 1000, 800)))
        assertNil(state.checked(windowServerRect: rect(28, 46, 1000, 600)))
    }

    @Test func windowServerDoesNotKnowTheWindow() {
        let state = settled(requested: (Point(x: 28, y: 46), CGSize(width: 1000, height: 800)), applied: rect(28, 46, 1000, 800))
        assertNil(state.checked(windowServerRect: nil))
    }

    @Test func giveOrTakeAPoint() {
        let state = settled(requested: (Point(x: 28, y: 46), CGSize(width: 1000, height: 800)), applied: rect(28, 46, 1000, 800))
        assertEquals(state.checked(windowServerRect: rect(28.5, 45.5, 1000.6, 799.5))?.applied.map(describe), "28.5,45.5 1000.6x799.5")
    }

    @Test func noWindowServerRectsToAskFor() {
        assertTrue(windowServerRects([]).isEmpty)
    }
}

private func settled(requested: (Point?, CGSize?), applied: Rect) -> FrameState {
    var state = FrameState(requested: RequestedFrame(topLeft: requested.0, size: requested.1), job: RunLoopJob(.cancellable))
    state.applied = applied
    return state
}

private func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> Rect {
    Rect(topLeftX: x, topLeftY: y, width: width, height: height)
}

private func describe(_ rect: Rect) -> String {
    func format(_ value: CGFloat) -> String { value == value.rounded() ? String(Int(value)) : String(Double(value)) }
    return "\(format(rect.topLeftX)),\(format(rect.topLeftY)) \(format(rect.width))x\(format(rect.height))"
}
