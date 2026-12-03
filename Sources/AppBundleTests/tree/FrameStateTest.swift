@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct FrameStateTest {
    @Test func jobYetToSetTheFrame() {
        let state = FrameState(requested: RequestedFrame(topLeft: Point(x: 28, y: 46), size: nil), job: RunLoopJob(.cancellable))
        assertNotNil(state.checked(windowServerRect: rect(500, 500, 1000, 800)))
        assertNil(state.checked(windowServerRect: rect(500, 500, 1000, 800))?.settled)
        assertNotNil(state.checked(windowServerRect: nil))
    }

    @Test func windowSettles() {
        let state = applied(requested: (Point(x: 28, y: 46), CGSize(width: 1000, height: 800)), previousRect: rect(3007, 1691, 1000, 800))
        let checked = state.checked(windowServerRect: rect(28, 46, 1000, 800))
        assertEquals(checked?.settled.map(describe), "28,46 1000x800")
        assertNil(checked?.previousRect)
        // Checked again, e.g. for a notification that came late
        assertEquals(checked?.checked(windowServerRect: rect(28, 46, 1000, 800))?.settled.map(describe), "28,46 1000x800")
    }

    @Test func positionOnlyMoveKeepsTheSize() {
        // E.g. a window shown from the corner
        let state = applied(requested: (Point(x: 28, y: 46), nil), previousRect: rect(3007, 1691, 1000, 800))
        assertEquals(state.checked(windowServerRect: rect(28, 46, 1000, 800))?.settled.map(describe), "28,46 1000x800")
        assertNil(state.checked(windowServerRect: rect(28, 46, 1200, 800)))
        // Any size, if the size it had isn't known
        let unknownSize = applied(requested: (Point(x: 28, y: 46), nil))
        assertEquals(unknownSize.checked(windowServerRect: rect(28, 46, 1200, 800))?.settled.map(describe), "28,46 1200x800")
    }

    @Test func sizeOnlyChangeKeepsThePosition() {
        let state = applied(requested: (nil, CGSize(width: 1000, height: 800)), previousRect: rect(28, 46, 700, 800))
        assertEquals(state.checked(windowServerRect: rect(28, 46, 1000, 800))?.settled.map(describe), "28,46 1000x800")
        assertNil(state.checked(windowServerRect: rect(100, 46, 1000, 800)))
    }

    @Test func cornerHideIsMovedUpByMacOs() {
        // macOS doesn't let the title bar go below the screen
        let state = applied(requested: (Point(x: 3007, y: 1691), nil), isCornerHide: true, previousRect: rect(28, 46, 1000, 800))
        assertEquals(state.checked(windowServerRect: rect(3007, 1660, 1000, 800))?.settled.map(describe), "3007,1660 1000x800")
        assertEquals(state.checked(windowServerRect: rect(3007, 1640, 1000, 800))?.settled.map(describe), "3007,1640 1000x800")
        assertEquals(state.checked(windowServerRect: rect(3007, 1691, 1000, 800))?.settled.map(describe), "3007,1691 1000x800")
        // Not where it was asked to be
        assertNil(state.checked(windowServerRect: rect(3007, 1500, 1000, 800)))
        assertNil(state.checked(windowServerRect: rect(3007, 1700, 1000, 800)))
        assertNil(state.checked(windowServerRect: rect(2900, 1660, 1000, 800)))
        // Resized meanwhile
        assertNil(state.checked(windowServerRect: rect(3007, 1660, 1200, 800)))
    }

    @Test func cornerHiddenWindowIsMovedOrResized() {
        let state = applied(requested: (Point(x: 3007, y: 1691), nil), isCornerHide: true, previousRect: rect(28, 46, 1000, 800))
        let settled = state.checked(windowServerRect: rect(3007, 1660, 1000, 800))
        assertNotNil(settled?.checked(windowServerRect: rect(3007, 1660, 1000, 800)))
        // E.g. the app moved it back on the screen
        assertNil(settled?.checked(windowServerRect: rect(28, 46, 1000, 800)))
        assertNil(settled?.checked(windowServerRect: rect(3007, 1660, 1200, 800)))
    }

    @Test func appKeepsTheWindowFromBeingThatSmall() {
        let state = applied(requested: (Point(x: 28, y: 46), CGSize(width: 500, height: 800)), previousRect: rect(3007, 1691, 1000, 800))
        let settled = state.checked(windowServerRect: rect(28, 46, 700, 800))
        assertEquals(settled?.settled.map(describe), "28,46 700x800")
        assertNotNil(settled?.checked(windowServerRect: rect(28, 46, 700, 800)))
        // Resized once it settled
        assertNil(settled?.checked(windowServerRect: rect(28, 46, 900, 800)))
        // Smaller than asked for beyond a cell snap, or elsewhere
        assertNil(state.checked(windowServerRect: rect(28, 46, 400, 800)))
        assertNil(state.checked(windowServerRect: rect(100, 46, 700, 800)))
    }

    @Test func appSnapsSizeDownToCharacterCells() {
        // E.g. a terminal shown from the corner rounds width/height down to whole character cells
        let state = applied(requested: (Point(x: 28, y: 46), CGSize(width: 1000, height: 800)), previousRect: rect(3007, 1691, 992, 786))
        let settled = state.checked(windowServerRect: rect(28, 46, 992, 786))
        assertEquals(settled?.settled.map(describe), "28,46 992x786")
        assertNotNil(settled?.checked(windowServerRect: rect(28, 46, 992, 786)))
        // Resized once it settled
        assertNil(settled?.checked(windowServerRect: rect(28, 46, 900, 786)))
        // An ignored growth (stayed at previousRect) does not falsely count as a cell snap after the grace period
        let appliedAt = ContinuousClock.now
        let ignoredGrow = applied(
            requested: (Point(x: 28, y: 46), CGSize(width: 1000, height: 800)),
            previousRect: rect(28, 46, 970, 800),
            appliedAt: appliedAt,
        )
        assertNil(ignoredGrow.checked(windowServerRect: rect(28, 46, 970, 800), now: appliedAt + .milliseconds(150)))
    }

    @Test func shrinkWaitsForWindowServerBeforeSettlingAsMinSize() {
        let appliedAt = ContinuousClock.now
        let state = applied(
            requested: (Point(x: 28, y: 46), CGSize(width: 800, height: 800)),
            previousRect: rect(28, 46, 1000, 800),
            appliedAt: appliedAt,
        )
        // Still at the old wider rect while the window server commits the shrink: stays pending, doesn't freeze at 1000
        let pending = state.checked(windowServerRect: rect(28, 46, 1000, 800), now: appliedAt + .milliseconds(20))
        assertNotNil(pending)
        assertNil(pending?.settled)
        assertEquals(
            pending?.checked(windowServerRect: rect(28, 46, 800, 800), now: appliedAt + .milliseconds(40))?.settled.map(describe),
            "28,46 800x800",
        )
        // After the grace period, staying wider settles at the app's minimum width
        assertEquals(
            state.checked(windowServerRect: rect(28, 46, 1000, 800), now: appliedAt + .milliseconds(150))?.settled.map(describe),
            "28,46 1000x800",
        )
    }

    @Test func windowServerCatchesUpWithTheMove() {
        let appliedAt = ContinuousClock.now
        let state = applied(
            requested: (Point(x: 28, y: 46), CGSize(width: 1000, height: 800)),
            previousRect: rect(3007, 1691, 1000, 800),
            appliedAt: appliedAt,
        )
        // The window server still has the window where it was
        let stale = state.checked(windowServerRect: rect(3007, 1691, 1000, 800), now: appliedAt + .milliseconds(50))
        assertNotNil(stale)
        assertNil(stale?.settled)
        assertEquals(
            stale?.checked(windowServerRect: rect(28, 46, 1000, 800), now: appliedAt + .milliseconds(80))?.settled.map(describe),
            "28,46 1000x800",
        )
        // It doesn't take that long: something else moved the window back
        assertNil(state.checked(windowServerRect: rect(3007, 1691, 1000, 800), now: appliedAt + .milliseconds(100)))
        assertNil(state.checked(windowServerRect: rect(3007, 1691, 1000, 800), now: appliedAt + .milliseconds(150)))
    }

    @Test func movedOrResizedBySomethingElse() {
        let state = applied(requested: (Point(x: 28, y: 46), CGSize(width: 1000, height: 800)), previousRect: rect(3007, 1691, 1000, 800))
        assertNil(state.checked(windowServerRect: rect(300, 46, 1000, 800)))
        let settled = state.checked(windowServerRect: rect(28, 46, 1000, 800))
        assertNil(settled?.checked(windowServerRect: rect(300, 46, 1000, 800)))
        assertNil(settled?.checked(windowServerRect: rect(28, 46, 1000, 600)))
    }

    @Test func windowServerDoesNotKnowTheWindow() {
        let state = applied(requested: (Point(x: 28, y: 46), CGSize(width: 1000, height: 800)))
        assertNil(state.checked(windowServerRect: nil))
        assertNil(state.checked(windowServerRect: rect(28, 46, 1000, 800))?.checked(windowServerRect: nil))
    }

    @Test func giveOrTakeAPoint() {
        let state = applied(requested: (Point(x: 28, y: 46), CGSize(width: 1000, height: 800)))
        let settled = state.checked(windowServerRect: rect(28.5, 45.5, 1000.6, 799.5))
        assertEquals(settled?.settled.map(describe), "28.5,45.5 1000.6x799.5")
        assertNotNil(settled?.checked(windowServerRect: rect(28, 46, 1000, 800)))
    }

    @Test func noWindowServerRectsToAskFor() {
        assertTrue(windowServerRects([]).isEmpty)
    }

    @Test func windowIdInAxRefcon() {
        for id: UInt32 in [1, 42, 0x7FFF_FFFF, UInt32.max] {
            assertEquals(unsafe axRefconToNativeWindowId(nativeWindowIdToAxRefcon(id)), id)
        }
        assertNil(axRefconToNativeWindowId(nil))
    }

    @Test func frameCompletionIsMarkedOnce() {
        let completion = FrameCompletion()
        assertFalse(completion.isApplied)
        assertNil(completion.appliedAt)
        let first = ContinuousClock.now
        completion.markApplied(at: first)
        assertTrue(completion.isApplied)
        assertEquals(completion.appliedAt, first)
        // The first time counts
        completion.markApplied(at: first + .milliseconds(50))
        assertEquals(completion.appliedAt, first)
    }

    @Test func frameCompletionIsMarkedFromAnotherThread() async {
        let completion = FrameCompletion()
        let appliedAt = ContinuousClock.now
        await withCheckedContinuation { cont in
            Thread {
                completion.markApplied(at: appliedAt)
                cont.resume()
            }.start()
        }
        assertEquals(completion.appliedAt, appliedAt)
    }

    @Test func frameCompletionIsMarkedConcurrently() async {
        let completion = FrameCompletion()
        let start = ContinuousClock.now
        await withTaskGroup(of: Void.self) { group in
            for i in 0 ..< 100 {
                group.addTask { completion.markApplied(at: start + .milliseconds(i)) }
                group.addTask { _ = completion.isApplied }
            }
        }
        assertTrue(completion.isApplied)
        assertNotNil(completion.appliedAt)
    }

    @Test func stateSeesTheFrameAppliedByTheAppThread() async {
        let completion = FrameCompletion()
        let state = FrameState(
            requested: RequestedFrame(topLeft: Point(x: 28, y: 46), size: CGSize(width: 1000, height: 800)),
            job: RunLoopJob(.cancellable),
            previousRect: rect(3007, 1691, 1000, 800),
            completion: completion,
        )
        // The job is yet to set the frame: wherever the window is, it's going to be moved
        assertFalse(state.isApplied)
        assertNil(state.checked(windowServerRect: rect(300, 46, 1000, 800))?.settled)
        assertNotNil(state.checked(windowServerRect: rect(300, 46, 1000, 800)))

        let appliedAt = ContinuousClock.now
        await withCheckedContinuation { cont in
            Thread {
                completion.markApplied(at: appliedAt)
                cont.resume()
            }.start()
        }
        // The same state, and its copies, see it right away
        assertTrue(state.isApplied)
        assertEquals(state.appliedAt, appliedAt)
        assertNil(state.checked(windowServerRect: rect(300, 46, 1000, 800)))
        assertNotNil(state.checked(windowServerRect: rect(3007, 1691, 1000, 800), now: appliedAt + .milliseconds(20)))
        assertEquals(state.checked(windowServerRect: rect(28, 46, 1000, 800))?.settled.map(describe), "28,46 1000x800")
    }

    @Test func statesOfDifferentJobsDontShareTheCompletion() {
        let first = FrameState(requested: RequestedFrame(topLeft: Point(x: 28, y: 46), size: nil), job: RunLoopJob(.cancellable))
        let second = FrameState(requested: RequestedFrame(topLeft: Point(x: 28, y: 46), size: nil), job: RunLoopJob(.cancellable))
        first.completion.markApplied(at: .now)
        assertTrue(first.isApplied)
        assertFalse(second.isApplied)
    }

    @Test func sizeIsKnownOnceTheWindowSettled() {
        let state = applied(requested: (Point(x: 28, y: 46), CGSize(width: 1000, height: 800)), previousRect: rect(3007, 1691, 700, 800))
        // The job could have changed the size, or a part of it
        assertNil(state.knownSize)
        assertEquals(state.checked(windowServerRect: rect(28, 46, 1000, 800))?.knownSize, CGSize(width: 1000, height: 800))
        // The size that the app kept the window at
        assertEquals(state.checked(windowServerRect: rect(28, 46, 1100, 800))?.knownSize, CGSize(width: 1100, height: 800))
        // Not yet applied
        let pending = FrameState(requested: RequestedFrame(topLeft: Point(x: 28, y: 46), size: nil), job: RunLoopJob(.cancellable), previousRect: rect(0, 0, 700, 800))
        assertNil(pending.knownSize)
    }

    @Test func cornerHiddenWindowKeepsItsSizeForTheUnhide() {
        // The corner hide doesn't change the size: the window settles there with the size that it had
        let state = applied(requested: (Point(x: 3007, y: 1691), nil), isCornerHide: true, previousRect: rect(28, 46, 1000, 800))
        assertNil(state.knownSize)
        assertEquals(state.checked(windowServerRect: rect(3007, 1660, 1000, 800))?.knownSize, CGSize(width: 1000, height: 800))
        // Resized in the corner: not settled, and the state is dropped
        assertNil(state.checked(windowServerRect: rect(3007, 1660, 1200, 800)))
    }

    @Test func sizeIsNotReliedOnWhileACheckIsDeferred() {
        var settled = applied(requested: (Point(x: 28, y: 46), CGSize(width: 1000, height: 800)))
            .checked(windowServerRect: rect(28, 46, 1000, 800))
        assertEquals(settled?.knownSize, CGSize(width: 1000, height: 800))
        // A reported move or resize is yet to be checked
        settled?.isCheckDeferred = true
        assertNil(settled?.knownSize)
    }
}

private func applied(
    requested: (Point?, CGSize?),
    isCornerHide: Bool = false,
    previousRect: Rect? = nil,
    appliedAt: ContinuousClock.Instant = .now,
) -> FrameState {
    var state = FrameState(
        requested: RequestedFrame(topLeft: requested.0, size: requested.1),
        isCornerHide: isCornerHide,
        job: RunLoopJob(.cancellable),
        previousRect: previousRect,
    )
    state.isApplied = true
    state.appliedAt = appliedAt
    return state
}

private func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> Rect {
    Rect(topLeftX: x, topLeftY: y, width: width, height: height)
}

private func describe(_ rect: Rect) -> String {
    func format(_ value: CGFloat) -> String { value == value.rounded() ? String(Int(value)) : String(Double(value)) }
    return "\(format(rect.topLeftX)),\(format(rect.topLeftY)) \(format(rect.width))x\(format(rect.height))"
}
