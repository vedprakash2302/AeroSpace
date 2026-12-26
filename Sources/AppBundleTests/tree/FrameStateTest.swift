@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct FrameStateTest {
    @Test func clampedSizeHintIsLimitedToItsOwnSettledTile() throws {
        let slot = rect(28, 46, 800, 720)
        let clamped = rect(28, 46, 864, 720)
        let request = (slot.topLeftCorner, slot.size)
        let frame = applied(requested: request, previousRect: rect(28, 46, 1200, 720))
        #expect(frame.settledTileRect(for: slot) == nil)
        var checked = try #require(frame.checked(windowServerRect: clamped))
        #expect(checked.settledTileRect(for: slot) == clamped)
        #expect(checked.settledTileRect(for: rect(28, 46, 900, 720)) == nil)
        #expect(checked.settledTileRect(for: rect(100, 46, 800, 720)) == nil)
        checked.isCheckDeferred = true // Another move arrived while the app was in the background.
        #expect(checked.settledTileRect(for: slot) == nil)
        let parked = applied(requested: request, isCornerHide: true).checked(windowServerRect: slot)
        #expect(parked?.settledTileRect(for: slot) == nil)
    }

    @Test func slowResizeCannotConfirmTheOldSizeAgainstTheNewLayout() {
        let start = ContinuousClock.now
        let old = rect(28, 46, 1000, 800)
        let desired = rect(28, 46, 800, 800)
        let request = RequestedFrame(topLeft: desired.topLeftCorner, size: desired.size)
        var state = FrameState(requested: request, job: RunLoopJob(.cancellable), previousRect: old)
        #expect(!state.canConfirmBorder(rect: old, sampledAt: start + .milliseconds(100)))
        state.appliedAt = start + .milliseconds(180)
        // The read may have started before the frame landed and not returned until much later.
        #expect(!state.canConfirmBorder(rect: old, sampledAt: start + .milliseconds(170)))
        #expect(!state.canConfirmBorder(rect: old, sampledAt: start + .milliseconds(195)))
        #expect(state.canConfirmBorder(rect: desired, sampledAt: start + .milliseconds(195)))
        // A real app minimum or terminal grid remains authoritative once the frame has settled.
        #expect(state.canConfirmBorder(rect: rect(28, 46, 824, 800), sampledAt: start + .milliseconds(290)))
    }

    @Test func restoreRetryMustNotClobberPendingOrNewerFrames() {
        let now = ContinuousClock.now
        let frame = RequestedFrame(topLeft: Point(x: 28, y: 46), size: CGSize(width: 1672, height: 1039))
        var state = FrameState(requested: frame, job: RunLoopJob(.cancellable))
        assertFalse(state.canRetryRestore(frame, sampledAt: now))
        state.appliedAt = now
        assertFalse(state.canRetryRestore(frame, sampledAt: now - .milliseconds(1)))
        assertFalse(state.canRetryRestore(frame, sampledAt: now + .milliseconds(99)))
        assertTrue(state.canRetryRestore(frame, sampledAt: now + .milliseconds(150)))
        let moved = RequestedFrame(topLeft: Point(x: 108, y: 100), size: frame.size)
        assertFalse(state.canRetryRestore(moved, sampledAt: now + .seconds(1)))
    }

    @Test func failedRestoreCanRetryButParkingCannot() {
        let frame = RequestedFrame(topLeft: Point(x: 28, y: 46), size: nil)
        let job = RunLoopJob(.cancellable)
        job.cancel()
        assertTrue(FrameState(requested: frame, job: job).canRetryRestore(frame, sampledAt: .now))
        assertFalse(FrameState(requested: frame, isCornerHide: true, job: job).canRetryRestore(frame, sampledAt: .now))
    }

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
        let appliedAt = ContinuousClock.now
        let state = applied(
            requested: (Point(x: 28, y: 46), CGSize(width: 1000, height: 800)),
            previousRect: rect(3007, 1691, 992, 786),
            appliedAt: appliedAt,
        )
        // Moved, but not resized yet, as far as it's known before the grace period ends
        let pending = state.checked(windowServerRect: rect(28, 46, 992, 786), now: appliedAt + .milliseconds(20))
        assertNotNil(pending)
        assertNil(pending?.settled)
        let settled = state.checked(windowServerRect: rect(28, 46, 992, 786), now: appliedAt + .milliseconds(150))
        assertEquals(settled?.settled.map(describe), "28,46 992x786")
        assertNotNil(settled?.checked(windowServerRect: rect(28, 46, 992, 786)))
        // Resized once it settled
        assertNil(settled?.checked(windowServerRect: rect(28, 46, 900, 786)))
        // An ignored growth (stayed at previousRect) does not falsely count as a cell snap after the grace period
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

    @Test func verifiedFloatingResizeSeedsOnlyMissingHistory() throws {
        let screen = rect(0, 0, 1728, 1117)
        let start = rect(424, 255, 881, 640)
        let target = rect(399, 230, 931, 690)
        #expect(frameEnvelopeForResize(previous: nil, verified: nil) { _ in screen } == nil)
        let env = try #require(frameEnvelopeForResize(previous: nil, verified: start) { _ in screen })
        #expect(sizeMatchStatus(envelope: env, target: target.size) == .differs)
        #expect(frameSetOrder(envelope: env, targetTopLeft: target.topLeftCorner, targetSize: target.size) { _ in screen } == .positionThenSize)
        var pending = FrameState(requested: RequestedFrame(topLeft: target.topLeftCorner, size: target.size),
                                 job: RunLoopJob(.cancellable), previousRect: start, envelopeBefore: env)
        let widened = frameEnvelopeForResize(previous: pending, verified: start) { _ in screen }
        #expect(widened?.settledSize == nil)
        #expect(widened?.maxWidth == target.width)
        pending.isCheckDeferred = true
        #expect(frameEnvelopeForResize(previous: pending, verified: start) { _ in screen } == nil)
    }

    @Test func maximumSizeKeepsTheResizeJobForRecenteringOnlyAtItsRequestedPosition() {
        let target = rect(339, 155, 750, 670)
        let capped = rect(339, 155, 650, 670)
        let requested = RequestedFrame(topLeft: target.topLeftCorner, size: target.size)
        for floating in [false, true] {
            let state = FrameState(requested: requested, isFloatingResize: floating, job: RunLoopJob(.cancellable))
            state.completion.markApplied(at: .now)
            #expect(state.checked(windowServerRect: capped)?.settled == (floating ? capped : nil))
            #expect(state.checked(windowServerRect: rect(341, 156, 650, 670)) == nil)
            #expect(state.checked(windowServerRect: nil) == nil)
        }
    }

    @Test func aNewPlacementCanOvertakeAClampedResizeWithoutConfirmingItsIntermediateFrame() throws {
        let now = ContinuousClock.now
        let earlier = rect(564, 380, 300, 220)
        let destination = rect(380, 287, 490, 360)
        let state = FrameState(requested: RequestedFrame(topLeft: destination.topLeftCorner, size: destination.size),
                               followsUnsettledResize: true, job: RunLoopJob(.cancellable),
                               previousRect: rect(514, 330, 400, 320), earlierRequestedRects: [earlier])
        state.completion.markApplied(at: now)
        for partial in [rect(564, 380, 340, 220), rect(380, 287, 340, 220)] {
            let check = try #require(state.checked(windowServerRect: partial, now: now + .milliseconds(10)))
            #expect(check.settled == nil)
            #expect(!check.canConfirmBorder(rect: partial, sampledAt: now + .milliseconds(10)))
            #expect(check.checked(windowServerRect: destination)?.settled == destination)
            #expect(state.checked(windowServerRect: partial, now: now + .milliseconds(110)) == nil)
        }
        #expect(state.checked(windowServerRect: rect(400, 350, 340, 220), now: now) == nil)
    }

    @Test func envelopeOnceSettled() {
        let screen = rect(0, 0, 1728, 1117)
        let state = applied(requested: (Point(x: 28, y: 46), CGSize(width: 1000, height: 800)), previousRect: rect(3007, 1691, 700, 800))
        let env = state.checked(windowServerRect: rect(28, 46, 1000, 800))?.currentEnvelope { _ in screen }
        assertEquals(env, FrameEnvelope(settled: rect(28, 46, 1000, 800), monitorVisibleRect: screen))
        // The size that the app kept the window at (clamped minimum size)
        let clampedEnv = state.checked(windowServerRect: rect(28, 46, 1100, 800))?.currentEnvelope { _ in screen }
        assertEquals(clampedEnv, FrameEnvelope(settled: rect(28, 46, 1100, 800), monitorVisibleRect: screen))
    }

    @Test func envelopeStaysConservativeUntilWindowServerConfirms() {
        let screen = rect(0, 0, 1728, 1117)
        let startEnv = FrameEnvelope(settled: rect(872, 41, 842, 1061), monitorVisibleRect: screen)
        // App reported applied for a 500px shrink, but could have clamped at 700px before WindowServer confirms
        var state = FrameState(
            requested: RequestedFrame(topLeft: Point(x: 1200, y: 41), size: CGSize(width: 500, height: 1061)),
            job: RunLoopJob(.cancellable),
            previousRect: rect(872, 41, 842, 1061),
            envelopeBefore: startEnv,
        )
        state.isApplied = true
        let env = state.currentEnvelope { _ in screen }
        assertNil(env?.settledSize)
        assertEquals(env?.minWidth, 500)
        assertEquals(env?.maxWidth, 842)
        // Doesn't trust unconfirmed 500px width to run positionThenSize at x=1150 (1150 + 842 > 1728)
        assertEquals(
            frameSetOrder(envelope: env, targetTopLeft: Point(x: 1150, y: 41), targetSize: CGSize(width: 560, height: 1061)) { _ in screen },
            .sizePositionSize,
        )
        // Failed job drops the envelope
        state.job.cancel()
        assertNil(state.currentEnvelope { _ in screen })
    }

    @Test func envelopeStaysO1AcrossManyDragTicks() {
        let screen = rect(0, 0, 1728, 1117)
        var env: FrameEnvelope? = FrameEnvelope(settled: rect(872, 41, 842, 1061), monitorVisibleRect: screen)
        // 15 consecutive shrink drag ticks without intermediate WindowServer settlement
        for tick in 1 ... 15 {
            let x = CGFloat(872 + tick * 10)
            let w = CGFloat(842 - tick * 10)
            assertEquals(sizeMatchStatus(envelope: env, target: CGSize(width: w, height: 1061)), .differs)
            assertEquals(frameSetOrder(envelope: env, targetTopLeft: Point(x: x, y: 41), targetSize: CGSize(width: w, height: 1061)) { _ in screen }, .sizeThenPosition)
            let state = FrameState(
                requested: RequestedFrame(topLeft: Point(x: x, y: 41), size: CGSize(width: w, height: 1061)),
                job: RunLoopJob(.cancellable),
                envelopeBefore: env,
            )
            env = state.currentEnvelope { _ in screen }
        }
        assertEquals(env?.minWidth, 692)
        assertEquals(env?.maxWidth, 842)
        // Without envelopeBefore, unknown
        let unknown = FrameState(requested: RequestedFrame(topLeft: Point(x: 28, y: 46), size: CGSize(width: 1000, height: 800)), job: RunLoopJob(.cancellable))
        assertNil(unknown.currentEnvelope { _ in screen })
        // Only a part of the frame is asked for
        let move = FrameState(requested: RequestedFrame(topLeft: Point(x: 28, y: 46), size: nil), job: RunLoopJob(.cancellable), envelopeBefore: env)
        assertNil(move.currentEnvelope { _ in screen })
    }

    @Test func cornerHiddenWindowKeepsItsSizeForTheUnhide() {
        let screen = rect(0, 0, 1728, 1117)
        // The corner hide doesn't change the size: the window settles there with the size that it had
        let state = applied(requested: (Point(x: 3007, y: 1691), nil), isCornerHide: true, previousRect: rect(28, 46, 1000, 800))
        assertNil(state.currentEnvelope { _ in screen })
        assertEquals(
            state.checked(windowServerRect: rect(3007, 1660, 1000, 800))?.currentEnvelope { _ in screen }?.settledSize,
            CGSize(width: 1000, height: 800),
        )
        // Resized in the corner: not settled, and the state is dropped
        assertNil(state.checked(windowServerRect: rect(3007, 1660, 1200, 800)))
    }

    @Test func envelopeIsNotReliedOnWhileACheckIsDeferred() {
        let screen = rect(0, 0, 1728, 1117)
        var settled = applied(requested: (Point(x: 28, y: 46), CGSize(width: 1000, height: 800)))
            .checked(windowServerRect: rect(28, 46, 1000, 800))
        assertEquals(settled?.currentEnvelope { _ in screen }?.settledSize, CGSize(width: 1000, height: 800))
        // A reported move or resize is yet to be checked
        settled?.isCheckDeferred = true
        assertNil(settled?.currentEnvelope { _ in screen })
    }

    @Test func sizeThenPositionIsCommittedHalfWay() {
        // A shrink from the left edge: the size is set first, where the window is
        let appliedAt = ContinuousClock.now
        let state = applied(
            requested: (Point(x: 972, y: 41), CGSize(width: 742, height: 1061)),
            previousRect: rect(872, 41, 842, 1061),
            appliedAt: appliedAt,
        )
        let halfWay = rect(872, 41, 742, 1061)
        // Still on the way: the state stays, without settling at the half way frame
        let pending = state.checked(windowServerRect: halfWay, now: appliedAt + .milliseconds(5))
        assertNotNil(pending)
        assertNil(pending?.settled)
        assertEquals(pending?.previousRect.map(describe), "872,41 842x1061")
        assertEquals(
            pending?.checked(windowServerRect: rect(972, 41, 742, 1061), now: appliedAt + .milliseconds(20))?.settled.map(describe),
            "972,41 742x1061",
        )
        // It doesn't take that long: something else moved the window
        assertNil(state.checked(windowServerRect: halfWay, now: appliedAt + .milliseconds(100)))
        assertNil(state.checked(windowServerRect: halfWay, now: appliedAt + .milliseconds(150)))
    }

    @Test func positionThenSizeIsCommittedHalfWay() {
        // A growth to the left: the window is moved first, at the size that it has
        let appliedAt = ContinuousClock.now
        let state = applied(
            requested: (Point(x: 872, y: 41), CGSize(width: 842, height: 1061)),
            previousRect: rect(972, 41, 742, 1061),
            appliedAt: appliedAt,
        )
        let halfWay = rect(872, 41, 742, 1061)
        let pending = state.checked(windowServerRect: halfWay, now: appliedAt + .milliseconds(5))
        assertNotNil(pending)
        assertNil(pending?.settled)
        assertEquals(
            pending?.checked(windowServerRect: rect(872, 41, 842, 1061), now: appliedAt + .milliseconds(20))?.settled.map(describe),
            "872,41 842x1061",
        )
        // Too small to be a size that the app clamped
        assertNil(state.checked(windowServerRect: halfWay, now: appliedAt + .milliseconds(100)))
    }

    @Test func halfWayFrameSettlesAsClampedOnlyAfterTheGracePeriod() {
        // The app doesn't let the window be smaller than it was: it looks the same as a move that is yet to be resized
        let appliedAt = ContinuousClock.now
        let state = applied(
            requested: (Point(x: 100, y: 46), CGSize(width: 800, height: 800)),
            previousRect: rect(28, 46, 1000, 800),
            appliedAt: appliedAt,
        )
        let pending = state.checked(windowServerRect: rect(100, 46, 1000, 800), now: appliedAt + .milliseconds(20))
        assertNotNil(pending)
        assertNil(pending?.settled)
        assertEquals(
            state.checked(windowServerRect: rect(100, 46, 1000, 800), now: appliedAt + .milliseconds(150))?.settled.map(describe),
            "100,46 1000x800",
        )
    }

    @Test func halfWayFrameOfAMoveOrResizeOnly() {
        // Nothing is half way when only the position, or only the size, is set
        let appliedAt = ContinuousClock.now
        let move = applied(requested: (Point(x: 100, y: 46), nil), previousRect: rect(28, 46, 1000, 800), appliedAt: appliedAt)
        assertNil(move.checked(windowServerRect: rect(28, 46, 800, 800), now: appliedAt + .milliseconds(5)))
        let resize = applied(requested: (nil, CGSize(width: 800, height: 800)), previousRect: rect(28, 46, 1000, 800), appliedAt: appliedAt)
        assertNil(resize.checked(windowServerRect: rect(100, 46, 1000, 800), now: appliedAt + .milliseconds(5)))
    }

    @Test func windowServerStillHasTheFrameOfTheTickBefore() {
        // Ticks of a drag: none of them settled yet
        let appliedAt = ContinuousClock.now
        let start = rect(872, 41, 842, 1061)
        let tick1 = applied(requested: (Point(x: 882, y: 41), CGSize(width: 832, height: 1061)), previousRect: start)
        assertEquals(tick1.unconfirmedRequestedRects.map(describe), ["882,41 832x1061"])
        let tick2 = applied(
            requested: (Point(x: 892, y: 41), CGSize(width: 822, height: 1061)),
            previousRect: start,
            earlierRequestedRects: tick1.unconfirmedRequestedRects,
            appliedAt: appliedAt,
        )
        let soon = appliedAt + .milliseconds(5)
        // Where the tick before put the window, or half way from there
        for frame in [rect(882, 41, 832, 1061), rect(882, 41, 822, 1061), rect(892, 41, 832, 1061)] {
            let pending = tick2.checked(windowServerRect: frame, now: soon)
            assertNotNil(pending)
            assertNil(pending?.settled)
        }
        assertEquals(tick2.checked(windowServerRect: rect(892, 41, 822, 1061), now: soon)?.settled.map(describe), "892,41 822x1061")
        // Elsewhere
        assertNil(tick2.checked(windowServerRect: rect(950, 41, 822, 1061), now: soon))
        // It doesn't take that long
        assertNil(tick2.checked(windowServerRect: rect(882, 41, 832, 1061), now: appliedAt + .milliseconds(150)))
    }

    @Test func unconfirmedRequestedRectsAreFewAndGoOnceSettled() {
        let first = rect(10, 10, 100, 100)
        let second = rect(20, 20, 100, 100)
        let state = applied(requested: (Point(x: 30, y: 30), CGSize(width: 100, height: 100)), earlierRequestedRects: [second, first])
        assertEquals(state.unconfirmedRequestedRects.map(describe), ["30,30 100x100", "20,20 100x100"])
        assertEquals(state.checked(windowServerRect: rect(30, 30, 100, 100))?.unconfirmedRequestedRects.count, 0)
        // Only a frame with both the position and the size counts
        let move = applied(requested: (Point(x: 30, y: 30), nil), earlierRequestedRects: [second])
        assertEquals(move.unconfirmedRequestedRects.map(describe), ["20,20 100x100"])
    }

    @Test func cornerHideIsNotHalfWay() {
        let appliedAt = ContinuousClock.now
        let state = applied(
            requested: (Point(x: 3007, y: 1691), nil),
            isCornerHide: true,
            previousRect: rect(28, 46, 1000, 800),
            earlierRequestedRects: [rect(500, 46, 1000, 800)],
            appliedAt: appliedAt,
        )
        // Where it was: still on the way
        assertNotNil(state.checked(windowServerRect: rect(28, 46, 1000, 800), now: appliedAt + .milliseconds(5)))
        assertNil(state.checked(windowServerRect: rect(500, 46, 1000, 800), now: appliedAt + .milliseconds(5)))
    }

    @Test func frameJobIsPendingUntilApplied() {
        let state = FrameState(requested: RequestedFrame(topLeft: Point(x: 28, y: 46), size: nil), job: RunLoopJob(.cancellable))
        assertFalse(isFrameChangePending(job: nil, frame: nil))
        assertTrue(isFrameChangePending(job: state.job, frame: state))
        state.completion.markApplied(at: .now)
        assertFalse(isFrameChangePending(job: state.job, frame: state))
        // A job of another kind, e.g. for native fullscreen
        let other = RunLoopJob(.cancellable)
        assertTrue(isFrameChangePending(job: other, frame: state))
        assertTrue(isFrameChangePending(job: other, frame: nil))
        other.cancel()
        assertFalse(isFrameChangePending(job: other, frame: nil))
    }

    @Test func frameJobIsDroppedWithTheFrameThatSomethingElseChanged() {
        // E.g. the user drags the edge of the window that AeroSpace put in place
        let windowId: OpaqueWindowId = 1
        let state = applied(requested: (Point(x: 28, y: 46), CGSize(width: 1000, height: 800)))
        var frames: [OpaqueWindowId: FrameState] = [windowId: state]
        var jobs: [OpaqueWindowId: RunLoopJob] = [windowId: state.job]
        dropFrameChangedBySomethingElse(windowId, frames: &frames, jobs: &jobs)
        assertNil(frames[windowId])
        assertNil(jobs[windowId])
        // Every tick of the drag gets the frame from the window server, rather than ask the app
        assertFalse(isFrameChangePending(job: jobs[windowId], frame: frames[windowId]))
    }

    @Test func jobOfAnotherKindStaysWhenTheFrameIsDropped() {
        let windowId: OpaqueWindowId = 1
        let otherWindowId: OpaqueWindowId = 2
        let state = applied(requested: (Point(x: 28, y: 46), CGSize(width: 1000, height: 800)))
        let fullscreen = RunLoopJob(.cancellable)
        let otherJob = RunLoopJob(.cancellable)
        var frames: [OpaqueWindowId: FrameState] = [windowId: state]
        var jobs: [OpaqueWindowId: RunLoopJob] = [windowId: fullscreen, otherWindowId: otherJob]
        dropFrameChangedBySomethingElse(windowId, frames: &frames, jobs: &jobs)
        assertNil(frames[windowId])
        assertTrue(jobs[windowId] === fullscreen)
        assertTrue(isFrameChangePending(job: jobs[windowId], frame: frames[windowId]))
        // Nothing to drop
        dropFrameChangedBySomethingElse(otherWindowId, frames: &frames, jobs: &jobs)
        assertTrue(jobs[otherWindowId] === otherJob)
    }
}

private func applied(
    requested: (Point?, CGSize?),
    isCornerHide: Bool = false,
    previousRect: Rect? = nil,
    earlierRequestedRects: [Rect] = [],
    appliedAt: ContinuousClock.Instant = .now,
) -> FrameState {
    var state = FrameState(
        requested: RequestedFrame(topLeft: requested.0, size: requested.1),
        isCornerHide: isCornerHide,
        job: RunLoopJob(.cancellable),
        previousRect: previousRect,
        earlierRequestedRects: earlierRequestedRects,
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
