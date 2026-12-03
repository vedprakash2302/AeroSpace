@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct SetFrameTest {
    @Test func movedWindowKeepsItsSize() throws {
        // E.g. it's shown from the corner it was hidden in
        let window = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        assertTrue(try setFrame(window, Point(x: 28, y: 46), CGSize(width: 1460, height: 1617), RunLoopJob(.cancellable)))
        assertEquals(window.log, ["read size", "position 28,46", "read size"])
        assertEquals(window.position, Point(x: 28, y: 46))
    }

    @Test func sizeOffByLessThanAPoint() throws {
        let window = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        assertTrue(try setFrame(window, Point(x: 28, y: 46), CGSize(width: 1460.6, height: 1616.5), RunLoopJob(.cancellable)))
        assertEquals(window.log, ["read size", "position 28,46", "read size"])
    }

    @Test func resizedWindow() throws {
        let window = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        assertTrue(try setFrame(window, Point(x: 28, y: 46), CGSize(width: 1000, height: 1617), RunLoopJob(.cancellable)))
        // Size first, then the position, then the size again. See setFrame
        assertEquals(window.log, ["read size", "size 1000x1617", "position 28,46", "size 1000x1617"])
        assertEquals(window.size, CGSize(width: 1000, height: 1617))
    }

    @Test func moveChangesTheSize() throws {
        let window = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        window.sizeAfterMove = CGSize(width: 1200, height: 1000)
        assertTrue(try setFrame(window, Point(x: 28, y: 46), CGSize(width: 1460, height: 1617), RunLoopJob(.cancellable)))
        assertEquals(window.log, ["read size", "position 28,46", "read size", "size 1460x1617"])
        assertEquals(window.size, CGSize(width: 1460, height: 1617))
    }

    @Test func sizeCantBeRead() throws {
        let window = FakeAxWindow(size: nil)
        assertTrue(try setFrame(window, Point(x: 28, y: 46), CGSize(width: 1460, height: 1617), RunLoopJob(.cancellable)))
        assertEquals(window.log, ["read size", "size 1460x1617", "position 28,46", "size 1460x1617"])
    }

    @Test func onlyTheSize() throws {
        let same = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        assertTrue(try setFrame(same, nil, CGSize(width: 1460, height: 1617), RunLoopJob(.cancellable)))
        assertEquals(same.log, ["read size"])

        let other = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        assertTrue(try setFrame(other, nil, CGSize(width: 1000, height: 1617), RunLoopJob(.cancellable)))
        assertEquals(other.log, ["read size", "size 1000x1617"])
    }

    @Test func onlyThePosition() throws {
        // E.g. it's hidden in the corner
        let window = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        assertTrue(try setFrame(window, Point(x: 3007, y: 1691), nil, RunLoopJob(.cancellable)))
        assertEquals(window.log, ["position 3007,1691"])
    }

    @Test func refusedChanges() throws {
        let moved = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        moved.refusesPosition = true
        assertFalse(try setFrame(moved, Point(x: 28, y: 46), CGSize(width: 1460, height: 1617), RunLoopJob(.cancellable)))

        // E.g. the app doesn't allow it to be that narrow
        let resized = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        resized.refusesSize = true
        assertFalse(try setFrame(resized, Point(x: 28, y: 46), CGSize(width: 1000, height: 1617), RunLoopJob(.cancellable)))
        assertEquals(resized.size, CGSize(width: 1460, height: 1617))

        let notFixed = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        notFixed.sizeAfterMove = CGSize(width: 1200, height: 1000)
        notFixed.refusesSize = true
        assertFalse(try setFrame(notFixed, Point(x: 28, y: 46), CGSize(width: 1460, height: 1617), RunLoopJob(.cancellable)))
        assertEquals(notFixed.log, ["read size", "position 28,46", "read size", "size 1460x1617"])
    }

    @Test func sizeUnknownAfterTheMove() throws {
        let window = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        window.isSizeUnknownAfterMove = true
        assertTrue(try setFrame(window, Point(x: 28, y: 46), CGSize(width: 1460, height: 1617), RunLoopJob(.cancellable)))
        assertEquals(window.log, ["read size", "position 28,46", "read size", "size 1460x1617"])
    }

    @Test func sizeNotVerifiedAfterAMoveThatCantChangeIt() throws {
        let window = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        window.sizeAfterMove = CGSize(width: 1200, height: 1000)
        assertTrue(try setFrame(window, Point(x: 28, y: 46), CGSize(width: 1460, height: 1617), RunLoopJob(.cancellable), verifySizeAfterMove: false))
        assertEquals(window.log, ["read size", "position 28,46"])

        // A resize is the same either way
        let resized = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        assertTrue(try setFrame(resized, Point(x: 28, y: 46), CGSize(width: 1000, height: 1617), RunLoopJob(.cancellable), verifySizeAfterMove: false))
        assertEquals(resized.log, ["read size", "size 1000x1617", "position 28,46", "size 1000x1617"])
    }

    @Test func sizeIsVerifiedAfterAMoveToAnotherMonitor() {
        let left = Rect(topLeftX: 0, topLeftY: 0, width: 1000, height: 800)
        let right = Rect(topLeftX: 1000, topLeftY: 0, width: 1000, height: 800)
        func monitor(_ point: Point) -> Rect { point.x < 1000 ? left : right }
        let window = Rect(topLeftX: 100, topLeftY: 100, width: 400, height: 300)

        assertFalse(shouldVerifySizeAfterMove(monitorsCount: 1, previousRect: window, targetTopLeft: Point(x: 1500, y: 100), monitorRectForPoint: monitor))
        assertFalse(shouldVerifySizeAfterMove(monitorsCount: 1, previousRect: nil, targetTopLeft: Point(x: 1500, y: 100), monitorRectForPoint: monitor))
        assertFalse(shouldVerifySizeAfterMove(monitorsCount: 2, previousRect: window, targetTopLeft: Point(x: 600, y: 400), monitorRectForPoint: monitor))
        assertTrue(shouldVerifySizeAfterMove(monitorsCount: 2, previousRect: window, targetTopLeft: Point(x: 1500, y: 100), monitorRectForPoint: monitor))
        // Where the window is isn't known
        assertTrue(shouldVerifySizeAfterMove(monitorsCount: 2, previousRect: nil, targetTopLeft: Point(x: 600, y: 400), monitorRectForPoint: monitor))
    }

    @Test func cancelledWhileReadingTheSize() {
        let window = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        let job = RunLoopJob(.cancellable)
        window.afterRequest = { job.cancel() }
        #expect(throws: CancellationError.self) {
            try setFrame(window, Point(x: 28, y: 46), CGSize(width: 1460, height: 1617), job)
        }
        assertEquals(window.log, ["read size"])
    }

    @Test func knownSizeThatMatchesIsNotAskedFor() throws {
        let window = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        let size = CGSize(width: 1460, height: 1617)
        assertTrue(try setFrame(window, Point(x: 28, y: 46), size, RunLoopJob(.cancellable), verifySizeAfterMove: false, sizeMatch: .matches))
        assertEquals(window.log, ["position 28,46"])
        // A move to another monitor still checks the size after it
        let moved = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        moved.sizeAfterMove = CGSize(width: 1200, height: 1000)
        assertTrue(try setFrame(moved, Point(x: 28, y: 46), size, RunLoopJob(.cancellable), sizeMatch: .matches))
        assertEquals(moved.log, ["position 28,46", "read size", "size 1460x1617"])
    }

    @Test func knownSizeThatDiffersIsNotAskedFor() throws {
        let window = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        assertTrue(try setFrame(window, Point(x: 28, y: 46), CGSize(width: 1000, height: 1617), RunLoopJob(.cancellable), sizeMatch: .differs))
        assertEquals(window.log, ["size 1000x1617", "position 28,46", "size 1000x1617"])
        assertEquals(window.size, CGSize(width: 1000, height: 1617))

        let sizeOnly = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        assertTrue(try setFrame(sizeOnly, nil, CGSize(width: 1000, height: 1617), RunLoopJob(.cancellable), sizeMatch: .differs))
        assertEquals(sizeOnly.log, ["size 1000x1617"])
    }

    @Test func unknownSizeIsAskedFor() throws {
        let same = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        assertTrue(try setFrame(same, Point(x: 28, y: 46), CGSize(width: 1460, height: 1617), RunLoopJob(.cancellable), verifySizeAfterMove: false, sizeMatch: .unknown))
        assertEquals(same.log, ["read size", "position 28,46"])

        let other = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        assertTrue(try setFrame(other, Point(x: 28, y: 46), CGSize(width: 1000, height: 1617), RunLoopJob(.cancellable), sizeMatch: .unknown))
        assertEquals(other.log, ["read size", "size 1000x1617", "position 28,46", "size 1000x1617"])
    }

    @Test func knownSizeDoesNotMatterForAMove() throws {
        // E.g. it's hidden in the corner
        let window = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        assertTrue(try setFrame(window, Point(x: 3007, y: 1691), nil, RunLoopJob(.cancellable), sizeMatch: .differs))
        assertEquals(window.log, ["position 3007,1691"])
    }

    @Test func sizeIsSetOnceWhenTheOrderIsKnown() throws {
        let shrunk = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        assertTrue(try setFrame(shrunk, Point(x: 28, y: 46), CGSize(width: 1000, height: 1617), RunLoopJob(.cancellable), sizeMatch: .differs, setOrder: .sizeThenPosition))
        assertEquals(shrunk.log, ["size 1000x1617", "position 28,46"])
        assertEquals(shrunk.size, CGSize(width: 1000, height: 1617))
        assertEquals(shrunk.position, Point(x: 28, y: 46))

        let grown = FakeAxWindow(size: CGSize(width: 1000, height: 1617))
        assertTrue(try setFrame(grown, Point(x: 28, y: 46), CGSize(width: 1460, height: 1617), RunLoopJob(.cancellable), sizeMatch: .differs, setOrder: .positionThenSize))
        assertEquals(grown.log, ["position 28,46", "size 1460x1617"])
        assertEquals(grown.size, CGSize(width: 1460, height: 1617))

        // The size that the app tells counts
        let asked = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        assertTrue(try setFrame(asked, Point(x: 28, y: 46), CGSize(width: 1000, height: 1617), RunLoopJob(.cancellable), setOrder: .sizeThenPosition))
        assertEquals(asked.log, ["read size", "size 1000x1617", "position 28,46"])

        // The order doesn't matter if the size matches
        let moved = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        assertTrue(try setFrame(moved, Point(x: 28, y: 46), CGSize(width: 1460, height: 1617), RunLoopJob(.cancellable), verifySizeAfterMove: false, sizeMatch: .matches, setOrder: .positionThenSize))
        assertEquals(moved.log, ["position 28,46"])

        // Nor if only one of them is set
        let sizeOnly = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        assertTrue(try setFrame(sizeOnly, nil, CGSize(width: 1000, height: 1617), RunLoopJob(.cancellable), sizeMatch: .differs, setOrder: .positionThenSize))
        assertEquals(sizeOnly.log, ["size 1000x1617"])
    }

    @Test func refusedChangeWithTwoSets() throws {
        let window = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        window.refusesSize = true
        assertFalse(try setFrame(window, Point(x: 28, y: 46), CGSize(width: 1000, height: 1617), RunLoopJob(.cancellable), sizeMatch: .differs, setOrder: .sizeThenPosition))
        assertEquals(window.log, ["size 1000x1617", "position 28,46"])

        let other = FakeAxWindow(size: CGSize(width: 1000, height: 1617))
        other.refusesPosition = true
        assertFalse(try setFrame(other, Point(x: 28, y: 46), CGSize(width: 1460, height: 1617), RunLoopJob(.cancellable), sizeMatch: .differs, setOrder: .positionThenSize))
        assertEquals(other.log, ["position 28,46", "size 1460x1617"])
    }

    @Test func cancelledBetweenTwoSets() {
        let window = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        let job = RunLoopJob(.cancellable)
        window.afterRequest = { job.cancel() }
        #expect(throws: CancellationError.self) {
            try setFrame(window, Point(x: 28, y: 46), CGSize(width: 1000, height: 1617), job, sizeMatch: .differs, setOrder: .sizeThenPosition)
        }
        assertEquals(window.log, ["size 1000x1617"])
    }

    @Test func sizeMatch() {
        let screen = Rect(topLeftX: 0, topLeftY: 0, width: 1728, height: 1117)
        let size = CGSize(width: 1000, height: 800)
        assertEquals(sizeMatchStatus(envelope: nil, target: size), .unknown)
        let settled = FrameEnvelope(settled: Rect(topLeftX: 0, topLeftY: 0, width: 1000, height: 800), monitorVisibleRect: screen)
        assertEquals(sizeMatchStatus(envelope: settled, target: size), .matches)
        // Give or take a point
        assertEquals(sizeMatchStatus(envelope: settled, target: CGSize(width: 1000.6, height: 799.5)), .matches)
        assertEquals(sizeMatchStatus(envelope: settled, target: CGSize(width: 900, height: 800)), .differs)
        // Widened (unconfirmed) envelope never returns .matches, even if target equals a requested size
        let widened = settled.widened(by: Rect(topLeftX: 100, topLeftY: 0, width: 900, height: 800), monitorVisibleRect: screen)
        assertEquals(sizeMatchStatus(envelope: widened, target: CGSize(width: 900, height: 800)), .unknown)
        assertEquals(sizeMatchStatus(envelope: widened, target: CGSize(width: 950, height: 800)), .unknown)
        // Strictly outside the widened envelope is definitely different (skips redundant AXSize reads during drags)
        assertEquals(sizeMatchStatus(envelope: widened, target: CGSize(width: 850, height: 800)), .differs)
        assertEquals(sizeMatchStatus(envelope: widened, target: CGSize(width: 1050, height: 800)), .differs)
        assertEquals(sizeMatchStatus(envelope: widened, target: CGSize(width: 950, height: 700)), .differs)
    }

    @Test func setOrder() {
        let left = Rect(topLeftX: 0, topLeftY: 0, width: 1000, height: 800)
        let right = Rect(topLeftX: 1000, topLeftY: 0, width: 1000, height: 800)
        func monitor(_ point: Point) -> Rect { point.x < 1000 ? left : right }
        func envelope(_ rects: [Rect]) -> FrameEnvelope? {
            guard let first = rects.first else { return nil }
            return rects.dropFirst().reduce(FrameEnvelope(settled: first, monitorVisibleRect: monitor(first.center))) { acc, r in
                acc.widened(by: r, monitorVisibleRect: monitor(r.center))
            }
        }
        func order(_ current: [Rect], _ topLeft: Point, _ size: CGSize) -> FrameSetOrder {
            frameSetOrder(envelope: envelope(current), targetTopLeft: topLeft, targetSize: size, monitorVisibleRectForPoint: monitor)
        }
        let window = Rect(topLeftX: 100, topLeftY: 100, width: 400, height: 300)

        // Where the window is isn't known
        assertEquals(order([], Point(x: 100, y: 100), CGSize(width: 300, height: 300)), .sizePositionSize)
        // Smaller or the same on both sides
        assertEquals(order([window], Point(x: 600, y: 100), CGSize(width: 300, height: 300)), .sizeThenPosition)
        assertEquals(order([window], Point(x: 600, y: 100), CGSize(width: 400.4, height: 300)), .sizeThenPosition)
        // Bigger, and fits where it goes at the size that it has
        assertEquals(order([window], Point(x: 50, y: 50), CGSize(width: 500, height: 300)), .positionThenSize)
        assertEquals(order([window], Point(x: 0, y: 0), CGSize(width: 1000, height: 800)), .positionThenSize)
        // Bigger, and sticks out where it goes at the size that it has
        assertEquals(order([window], Point(x: 700, y: 50), CGSize(width: 500, height: 300)), .sizePositionSize)
        assertEquals(order([window], Point(x: 50, y: 600), CGSize(width: 500, height: 300)), .sizePositionSize)
        // Another monitor
        assertEquals(order([window], Point(x: 1100, y: 100), CGSize(width: 300, height: 300)), .sizePositionSize)
        assertEquals(order([window, Rect(topLeftX: 1100, topLeftY: 100, width: 400, height: 300)], Point(x: 100, y: 100), CGSize(width: 300, height: 300)), .sizePositionSize)
        // Every place the window can be counts (e.g. clamped app stayed wider than requested)
        let wider = Rect(topLeftX: 100, topLeftY: 100, width: 800, height: 300)
        assertEquals(order([wider, window], Point(x: 100, y: 100), CGSize(width: 600, height: 300)), .positionThenSize)
        assertEquals(order([wider, window], Point(x: 300, y: 100), CGSize(width: 600, height: 300)), .sizePositionSize)
        assertEquals(order([wider, window], Point(x: 300, y: 100), CGSize(width: 400, height: 300)), .sizeThenPosition)
    }

    @Test func cancelledWhileMoving() {
        let window = FakeAxWindow(size: CGSize(width: 1460, height: 1617))
        let job = RunLoopJob(.cancellable)
        window.afterRequest = { if window.log.last?.starts(with: "position") == true { job.cancel() } }
        #expect(throws: CancellationError.self) {
            try setFrame(window, Point(x: 28, y: 46), CGSize(width: 1460, height: 1617), job)
        }
        assertEquals(window.log, ["read size", "position 28,46"])
    }
}

private final class FakeAxWindow: AxFrameElement {
    /// Nil if the app doesn't tell
    var size: CGSize?
    var position = Point(x: 3007, y: 1691)
    var sizeAfterMove: CGSize? = nil
    var isSizeUnknownAfterMove = false
    var refusesSize = false
    var refusesPosition = false
    var afterRequest: () -> Void = {}
    var log: [String] = []

    init(size: CGSize?) { self.size = size }

    func getIndividual<Attr: ReadableAttr>(_ attr: Attr) -> Attr.T? {
        defer { afterRequest() }
        check(attr.key == Ax.sizeAttr.key)
        log.append("read size")
        return size as? Attr.T
    }

    func set<Attr: WritableAttr>(_ attr: Attr, _ value: Attr.T) -> Bool {
        defer { afterRequest() }
        switch attr.key {
            case Ax.sizeAttr.key:
                let value = value as! CGSize
                log.append("size \(Int(value.width))x\(Int(value.height))")
                if refusesSize { return false }
                size = value
            case Ax.topLeftCornerAttr.key:
                let value = value as! Point
                log.append("position \(Int(value.x)),\(Int(value.y))")
                if refusesPosition { return false }
                position = value
                if let sizeAfterMove { size = sizeAfterMove }
                if isSizeUnknownAfterMove { size = nil }
            default: die("Unexpected \(attr.key)")
        }
        return true
    }
}
