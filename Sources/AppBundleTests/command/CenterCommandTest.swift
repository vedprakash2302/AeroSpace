@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct CenterCommandTest {
    init() { setUpWorkspacesForTests() }

    @Test func testParseCommand() {
        #expect(parseCommand("center").errorOrNil == nil)
        #expect(parseCommand("center --window-id 1").errorOrNil == nil)
        #expect(parseCommand("center foo").errorOrNil != nil)
    }

    @Test func testFloatingWindowKeepsItsSizeInTheMiddle() async throws {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: Rect(topLeftX: 30, topLeftY: 40, width: 400, height: 300))
        _ = window.focusWindow()

        let result = await parseCommand("center").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        let rect = try #require(try await window.getAxRect(.nonCancellable))
        assertEquals(rect.size, CGSize(width: 400, height: 300))
        // The test monitor is 1920 x 1080
        assertEquals(rect.topLeftCorner, Point(x: 760, y: 390))
    }

    @Test func testTiledWindowIsntCentered() async {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        _ = window.focusWindow()

        let result = await parseCommand("center").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(result.exitCode.rawValue != 0)
        #expect(window.isFloating == false)
    }

    @Test func testWindowBiggerThanTheMonitorStartsAtItsCorner() {
        let area = Rect(topLeftX: 0, topLeftY: 25, width: 1000, height: 800)
        let frame = centeredFrame(CGSize(width: 1200, height: 600), in: area)
        assertEquals(frame.topLeftCorner, Point(x: 0, y: 125))
        assertEquals(frame.size, CGSize(width: 1200, height: 600))
    }
}
