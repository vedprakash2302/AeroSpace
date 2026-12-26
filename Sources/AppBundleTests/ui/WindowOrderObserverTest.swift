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
