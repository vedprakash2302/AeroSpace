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

    @Test func testFloatingWindowChangedSinceFillsTheScreenAgain() async throws {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: Rect(topLeftX: 100, topLeftY: 120, width: 400, height: 300))
        _ = window.focusWindow()

        await parseCommand("fullscreen").cmdOrDie.run(.defaultEnv, .emptyStdin)
        await parseCommand("resize smart -200").cmdOrDie.run(.defaultEnv, .emptyStdin) // The user made it smaller
        let resized = try #require(try await window.getAxRect(.nonCancellable))
        await parseCommand("fullscreen").cmdOrDie.run(.defaultEnv, .emptyStdin)
        var rect = try #require(try await window.getAxRect(.nonCancellable))
        assertEquals(rect.size, CGSize(width: 1920, height: 1080))

        await parseCommand("fullscreen").cmdOrDie.run(.defaultEnv, .emptyStdin)
        rect = try #require(try await window.getAxRect(.nonCancellable))
        assertEquals(rect.topLeftCorner, resized.topLeftCorner) // Where it was most recently
        assertEquals(rect.size, resized.size)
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

    @Test func testFillIsntForgottenForItsOwnFrameChanges() async {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: Rect(topLeftX: 100, topLeftY: 120, width: 400, height: 300))
        _ = window.focusWindow()
        await parseCommand("fullscreen").cmdOrDie.run(.defaultEnv, .emptyStdin)
        let filledAt = try! #require(window.floatingFill).filledAt
        forgetFloatingFillChangedElsewhere(window, now: filledAt + .milliseconds(300)) // The fill itself
        #expect(window.floatingFill != nil)
        forgetFloatingFillChangedElsewhere(window, now: filledAt + .seconds(5)) // E.g. a keyboard shortcut of macOS
        #expect(window.floatingFill == nil)
    }

    @Test func testResizingAFilledWindowFurtherKeepsTheFill() async {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: Rect(topLeftX: 100, topLeftY: 120, width: 400, height: 300))
        _ = window.focusWindow()
        await parseCommand("fullscreen --no-outer-gaps").cmdOrDie.run(.defaultEnv, .emptyStdin)
        await parseCommand("resize smart +100").cmdOrDie.run(.defaultEnv, .emptyStdin) // Already as big as it gets
        #expect(window.floatingFill != nil)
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
