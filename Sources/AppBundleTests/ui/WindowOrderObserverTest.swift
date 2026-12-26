@testable import AppBundle
import AppKit
import Common
import Testing

@Suite
struct WindowOrderObserverTest {
    private let rect = Rect(topLeftX: 28, topLeftY: 49, width: 800, height: 600)

    @Test func hiddenAndDestroyedWindowsAreBothGone() {
        assertEquals(WindowOrderEvent(rawEvent: 804, windowId: 7), .gone(7))
        assertEquals(WindowOrderEvent(rawEvent: 816, windowId: 7), .gone(7))
        assertEquals(WindowOrderEvent(rawEvent: 815, windowId: 7), .shown(7))
        assertEquals(WindowOrderEvent(rawEvent: 806, windowId: 7), .frameChanged(7))
        assertEquals(WindowOrderEvent(rawEvent: 807, windowId: 7), .frameChanged(7))
        assertEquals(WindowOrderEvent(rawEvent: 808, windowId: 7), nil)
    }

    @Test func onlyAnotherWindowOfTheAppInTheSamePlaceReplacesIt() {
        assertEquals(find([info(id: 2)]), 2)
        assertEquals(find([]), nil)
        assertEquals(find([info(id: 1)]), nil) // The window itself
        assertEquals(find([info(id: 2, pid: 9)]), nil)
        assertEquals(find([info(id: 2, layer: 3)]), nil)
        assertEquals(find([info(id: 2, alpha: 0)]), nil)
        assertEquals(find([info(id: 2, isOnScreen: false)]), nil)
        assertEquals(find([info(id: 2, width: 790)]), nil)
    }

    @Test func stalledTabLookupCannotKeepAClosedWindowOutlined() async {
        let release = DispatchSemaphore(value: 0)
        let answer = await fetchWindowInSamePlace(rect, ownerPid: 8, except: 1) {
            if release.wait(timeout: .now() + 1) == .timedOut { Issue.record("Border waited for the window list") }
            return [info(id: 2)]
        }
        release.signal()
        #expect(answer == nil)
    }

    private func find(_ infos: [[String: Any]]) -> CGWindowID? {
        windowInSamePlace(rect, ownerPid: 8, except: 1, in: infos)
    }

    private func info(id: Int, pid: Int = 8, layer: Int = 0, alpha: Double = 1, isOnScreen: Bool = true, width: CGFloat = 800) -> [String: Any] {
        [
            kCGWindowNumber as String: NSNumber(value: id),
            kCGWindowOwnerPID as String: NSNumber(value: pid),
            kCGWindowLayer as String: NSNumber(value: layer),
            kCGWindowAlpha as String: NSNumber(value: alpha),
            kCGWindowIsOnscreen as String: isOnScreen,
            kCGWindowBounds as String: CGRect(x: 28, y: 49, width: width, height: 600).dictionaryRepresentation,
        ]
    }
}

@MainActor
@Suite(.serializedGlobally)
struct TileRemovalBorderTest {
    init() { setUpWorkspacesForTests() }

    @Test func sameAppSurvivorWaitsForLayoutWithoutTheClosedTile() throws {
        let desk = Workspace.get(byName: "2")
        let other = Workspace.get(byName: "1")
        let main = TestWindow.new(id: 1, parent: desk.rootTilingContainer)
        let second = TestWindow.new(id: 2, parent: desk.rootTilingContainer)
        let third = TestWindow.new(id: 3, parent: desk.rootTilingContainer)
        let popup = TestWindow.new(id: 4, parent: desk.floatingWindowsContainer)
        let unrelated = TestWindow.new(id: 5, parent: other.rootTilingContainer)
        let now = ContinuousClock.now
        let firstClose = try #require(PendingTileRemoval(third, now: now))
        #expect(firstClose.holds(main, now: now + .milliseconds(30)))
        #expect(firstClose.holds(second, now: now + .milliseconds(33)))
        #expect(!firstClose.holds(third, now: now))
        #expect(!firstClose.holds(popup, now: now))
        #expect(!firstClose.holds(unrelated, now: now))
        #expect(PendingTileRemoval(popup) == nil)
        // An early layout, or a layout for a different monitor, cannot release the border.
        #expect(!firstClose.resolved(by: desk, now: now))
        third.closeAxWindow()
        #expect(!firstClose.resolved(by: other, now: now))
        #expect(firstClose.resolved(by: desk, now: now + .milliseconds(83)))
        // The next close can arrive before even the first layout has finished.
        let secondClose = try #require(PendingTileRemoval(second, now: now + .milliseconds(40)))
        #expect(secondClose.holds(main, now: now + .milliseconds(83)))
        #expect(!secondClose.resolved(by: desk, now: now + .milliseconds(83)))
        second.lifeStatus = .invisible
        #expect(secondClose.resolved(by: desk, now: now + .milliseconds(105)))
    }

    @Test func cancelledLayoutDoesNotSuppressTheBorderIndefinitely() throws {
        let desk = Workspace.get(byName: "2")
        let main = TestWindow.new(id: 1, parent: desk.rootTilingContainer)
        let closing = TestWindow.new(id: 2, parent: desk.rootTilingContainer)
        let now = ContinuousClock.now
        let removal = try #require(PendingTileRemoval(closing, now: now))
        #expect(removal.holds(main, now: now + .milliseconds(180)))
        #expect(!removal.holds(main, now: now + .milliseconds(250)))
        #expect(removal.resolved(by: desk, now: now + .milliseconds(250)))
    }
}
