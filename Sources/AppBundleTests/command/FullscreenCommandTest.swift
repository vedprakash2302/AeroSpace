@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct FullscreenCommandTest {
    init() { setUpWorkspacesForTests() }

    @Test func testFloatingWindowGoesBackToWhereItWas() async throws {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: Rect(topLeftX: 100, topLeftY: 120, width: 400, height: 300))
        window.isSticky = true // Pinned
        _ = window.focusWindow()

        assertEquals(await parseCommand("fullscreen").cmdOrDie.run(.defaultEnv, .emptyStdin).exitCode.rawValue, 0)
        var rect = try #require(try await window.getAxRect(.nonCancellable))
        // The test monitor is 1920 x 1080
        assertEquals(rect.topLeftCorner, Point(x: 0, y: 0))
        assertEquals(rect.size, CGSize(width: 1920, height: 1080))
        #expect(!window.isFullscreen) // It can be moved and resized like before

        assertEquals(await parseCommand("fullscreen").cmdOrDie.run(.defaultEnv, .emptyStdin).exitCode.rawValue, 0)
        rect = try #require(try await window.getAxRect(.nonCancellable))
        assertEquals(rect.topLeftCorner, Point(x: 100, y: 120))
        assertEquals(rect.size, CGSize(width: 400, height: 300))
        #expect(window.isSticky)
    }

    @Test func testFloatingWindowMovedSinceFillsTheScreenAgain() async throws {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: Rect(topLeftX: 100, topLeftY: 120, width: 400, height: 300))
        _ = window.focusWindow()

        await parseCommand("fullscreen").cmdOrDie.run(.defaultEnv, .emptyStdin)
        window.setAxFrame(Point(x: 300, y: 300), CGSize(width: 800, height: 500)) // The user made it smaller
        await parseCommand("fullscreen").cmdOrDie.run(.defaultEnv, .emptyStdin)
        var rect = try #require(try await window.getAxRect(.nonCancellable))
        assertEquals(rect.size, CGSize(width: 1920, height: 1080))

        await parseCommand("fullscreen").cmdOrDie.run(.defaultEnv, .emptyStdin)
        rect = try #require(try await window.getAxRect(.nonCancellable))
        assertEquals(rect.topLeftCorner, Point(x: 300, y: 300)) // Where it was most recently
    }

    @Test func testWindowThatKeepsItsSizeGoesBackToo() async throws {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: Rect(topLeftX: 100, topLeftY: 120, width: 400, height: 300))
        window.maxSizeForTests = CGSize(width: 400, height: 300) // E.g. a dialog: it can be moved, but not resized
        _ = window.focusWindow()

        await parseCommand("fullscreen").cmdOrDie.run(.defaultEnv, .emptyStdin)
        var rect = try #require(try await window.getAxRect(.nonCancellable))
        assertEquals(rect.topLeftCorner, Point(x: 0, y: 0))
        await parseCommand("fullscreen").cmdOrDie.run(.defaultEnv, .emptyStdin)
        rect = try #require(try await window.getAxRect(.nonCancellable))
        assertEquals(rect.topLeftCorner, Point(x: 100, y: 120))
    }

    @Test func testWindowThatKeepsItsSizeIsStillFilledOnAnotherMonitor() {
        // Filled on a 1920 x 1080 monitor, where the app kept it at 1440 x 900
        let big = Rect(topLeftX: 0, topLeftY: 0, width: 1920, height: 1080)
        let filled = Rect(topLeftX: 0, topLeftY: 0, width: 1440, height: 900)
        let fill = FloatingFill(
            number: 1,
            previous: RelativeRect(Rect(topLeftX: 100, topLeftY: 100, width: 800, height: 600), in: big),
            filled: RelativeRect(filled, in: big),
            filledSize: filled.size,
            noOuterGaps: true,
        )
        #expect(isStillFilled(filled, fill, area: big, target: big))
        // Moved to a monitor whose visible area is just as big as the window, at its size
        let small = Rect(topLeftX: 1920, topLeftY: 100, width: 1440, height: 900)
        #expect(isStillFilled(small, fill, area: small, target: small))
        // Moved to a bigger monitor, at its size
        let wide = Rect(topLeftX: -2560, topLeftY: 0, width: 2560, height: 1440)
        #expect(isStillFilled(Rect(topLeftX: -2560, topLeftY: 0, width: 1440, height: 900), fill, area: wide, target: wide))
        // Made small by the user
        #expect(!isStillFilled(Rect(topLeftX: 1920 + 300, topLeftY: 400, width: 600, height: 400), fill, area: small, target: small))
    }

    @Test func testAppCanKeepAFilledWindowABitSmaller() {
        let filled = Rect(topLeftX: 0, topLeftY: 0, width: 1920, height: 1080)
        #expect(isStillFilled(Rect(topLeftX: 0, topLeftY: 0, width: 1912, height: 1066), filled: filled))
        #expect(!isStillFilled(Rect(topLeftX: 300, topLeftY: 300, width: 800, height: 500), filled: filled))
    }

    @Test func testFloatingWindowThatIsntFilledIsAlreadyNotFullscreen() async {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: Rect(topLeftX: 100, topLeftY: 120, width: 400, height: 300))
        _ = window.focusWindow()
        let result = await parseCommand("fullscreen off").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        assertEquals(result.stderr, ["Already not fullscreen. Tip: use --fail-if-noop to exit with non-zero code"])
    }

    @Test func testTiledWindowStaysFullscreen() async {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        _ = window.focusWindow()
        await parseCommand("fullscreen").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(window.isFullscreen)
        await parseCommand("fullscreen").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(!window.isFullscreen)
    }
}
