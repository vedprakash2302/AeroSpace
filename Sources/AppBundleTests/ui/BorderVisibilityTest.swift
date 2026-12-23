@testable import AppBundle
import AppKit
import Common
import Testing

@Suite
struct BorderVisibilityTest {
    @Test func overviewCoverAndThumbnailAreInTheSameSnapshot() {
        let display = CGRect(x: -1440, y: -420, width: 1440, height: 900)
        func info(_ owner: String, _ bounds: CGRect) -> [String: Any] {
            [kCGWindowOwnerName as String: owner, kCGWindowLayer as String: Int(CGWindowLevelForKey(.dockWindow)),
             kCGWindowBounds as String: bounds.dictionaryRepresentation]
        }
        let thumbnail = info("Editor", display.insetBy(dx: 320, dy: 200))
        #expect(hasMissionControlCover(in: [thumbnail, info("Dock", display)], displayBounds: [.zero, display]))
        #expect(!hasMissionControlCover(in: [info("Editor", display), info("Dock", display.insetBy(dx: 0, dy: 410))], displayBounds: [display]))
    }

    private let main = Rect(topLeftX: 0, topLeftY: 38, width: 1728, height: 1079)
    private let other = Rect(topLeftX: -1920, topLeftY: -400, width: 1920, height: 1080)

    @Test func parkedWindowsAreReportedOnScreenEvenWithOnlyASliverShowing() {
        for x: CGFloat in [1727, -1671] {
            let parked = Rect(topLeftX: x, topLeftY: 1085, width: 1672, height: 1039)
            assertEquals(snapshot(parked).placement(for: 8, on: [main]), .offscreen)
        }
        let titleBar = Rect(topLeftX: 80, topLeftY: 1116, width: 800, height: 500)
        assertEquals(snapshot(titleBar).placement(for: 8, on: [main]), .offscreen)
    }

    @Test func visibilityRequiresASingleRealDisplayNotTheBoundingBox() {
        let spanning = Rect(topLeftX: -75, topLeftY: 100, width: 100, height: 200)
        assertEquals(snapshot(spanning).placement(for: 8, on: [main, other]), .visible)
        let external = Rect(topLeftX: -1500, topLeftY: -330, width: 800, height: 550)
        assertEquals(snapshot(external).placement(for: 8, on: [main, other]), .visible)
        assertEquals(snapshot(external).placement(for: 8, on: [main]), .offscreen)
        let gap = Rect(topLeftX: -700, topLeftY: 800, width: 500, height: 200)
        assertEquals(snapshot(gap).placement(for: 8, on: [main, other]), .offscreen)
        assertEquals(snapshot(main).placement(for: 8, on: []), .unavailable)
    }

    @Test func orderedOutTransparentOrEmptyWindowsAreNotTargets() {
        assertEquals(snapshot(main, isOnScreen: false).placement(for: 8, on: [main]), .unavailable)
        assertEquals(snapshot(main, alpha: 0).placement(for: 8, on: [main]), .unavailable)
        let empty = Rect(topLeftX: 100, topLeftY: 90, width: 0, height: 400)
        assertEquals(snapshot(empty).placement(for: 8, on: [main]), .unavailable)
        let small = Rect(topLeftX: 100, topLeftY: 90, width: 100, height: 12)
        assertEquals(snapshot(small).placement(for: 8, on: [main]), .visible)
    }

    @Test func reusedWindowNumberIsNeitherABorderTargetNorARetryCandidate() {
        assertEquals(snapshot(main).placement(for: 9, on: [main]), .unavailable)
        assertEquals(snapshot(other).placement(for: 9, on: [main]), .unavailable)
    }

    @Test func displayChangeDoesNotReviveADestroyedOrMinimizedWindow() {
        var visibility = BorderVisibility.visible
        visibility.invalidate()
        assertEquals(visibility, .unverified)
        for event in [kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification] {
            var hidden = BorderVisibility(notification: event).orDie()
            hidden.invalidate()
            assertFalse(hidden.canVerify)
        }
        assertEquals(BorderVisibility(notification: kAXWindowDeminiaturizedNotification), .unverified)
        assertNil(BorderVisibility(notification: kAXFocusedWindowChangedNotification))
    }

    private func snapshot(_ rect: Rect, isOnScreen: Bool = true, alpha: Double = 1) -> WindowServerSnapshot {
        WindowServerSnapshot(pid: 8, rect: rect, isOnScreen: isOnScreen, alpha: alpha)
    }
}
