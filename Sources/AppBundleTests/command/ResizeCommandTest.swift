@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct ResizeCommandTest {
    init() { setUpWorkspacesForTests() }

    @Test func testParseCommand() {
        testParseSingleCommandSucc("resize smart +10", ResizeCmdArgs(rawArgs: [], dimension: .smart, units: .add(10)))
        testParseSingleCommandSucc("resize smart -10", ResizeCmdArgs(rawArgs: [], dimension: .smart, units: .subtract(10)))
        testParseSingleCommandSucc("resize smart 10", ResizeCmdArgs(rawArgs: [], dimension: .smart, units: .set(10)))

        testParseSingleCommandSucc("resize smart-opposite +10", ResizeCmdArgs(rawArgs: [], dimension: .smartOpposite, units: .add(10)))
        testParseSingleCommandSucc("resize smart-opposite -10", ResizeCmdArgs(rawArgs: [], dimension: .smartOpposite, units: .subtract(10)))
        testParseSingleCommandSucc("resize smart-opposite 10", ResizeCmdArgs(rawArgs: [], dimension: .smartOpposite, units: .set(10)))

        testParseSingleCommandSucc("resize height 10", ResizeCmdArgs(rawArgs: [], dimension: .height, units: .set(10)))
        testParseSingleCommandSucc("resize width 10", ResizeCmdArgs(rawArgs: [], dimension: .width, units: .set(10)))

        testParseCommandFail("resize s 10", msg: """
            ERROR: Can't parse 's'.
                   Possible values: (width|height|smart|smart-opposite)
            """, exitCode: 2)
        testParseCommandFail("resize smart foo", msg: "ERROR: <number> argument must be a number", exitCode: 2)
    }

    @Test func testWidthAdd_growsTargetShrinksSiblings() async {
        var window1: Window!
        var window2: Window!
        var window3: Window!
        Workspace.get(byName: name).rootTilingContainer.apply {
            window1 = TestWindow.new(id: 1, parent: $0, adaptiveWeight: 4)
            window2 = TestWindow.new(id: 2, parent: $0, adaptiveWeight: 4)
            window3 = TestWindow.new(id: 3, parent: $0, adaptiveWeight: 4)
        }
        _ = window1.focusWindow()

        await parseCommand("resize width +2").cmdOrDie.run(.defaultEnv, .emptyStdin)
        // diff = +2, childDiff = 2 / (3 - 1) = 1
        assertEquals(window1.hWeight, 6)
        assertEquals(window2.hWeight, 3)
        assertEquals(window3.hWeight, 3)
    }

    @Test func testWidthSubtract_shrinksTargetGrowsSiblings() async {
        var window1: Window!
        var window2: Window!
        var window3: Window!
        Workspace.get(byName: name).rootTilingContainer.apply {
            window1 = TestWindow.new(id: 1, parent: $0, adaptiveWeight: 4)
            window2 = TestWindow.new(id: 2, parent: $0, adaptiveWeight: 4)
            window3 = TestWindow.new(id: 3, parent: $0, adaptiveWeight: 4)
        }
        _ = window1.focusWindow()

        await parseCommand("resize width -2").cmdOrDie.run(.defaultEnv, .emptyStdin)
        // diff = -2, childDiff = -1
        assertEquals(window1.hWeight, 2)
        assertEquals(window2.hWeight, 5)
        assertEquals(window3.hWeight, 5)
    }

    @Test func testWidthSet_diffIsAbsoluteMinusCurrent() async {
        var window1: Window!
        var window2: Window!
        var window3: Window!
        Workspace.get(byName: name).rootTilingContainer.apply {
            window1 = TestWindow.new(id: 1, parent: $0, adaptiveWeight: 4)
            window2 = TestWindow.new(id: 2, parent: $0, adaptiveWeight: 4)
            window3 = TestWindow.new(id: 3, parent: $0, adaptiveWeight: 4)
        }
        _ = window1.focusWindow()

        await parseCommand("resize width 6").cmdOrDie.run(.defaultEnv, .emptyStdin)
        // diff = 6 - 4 = 2, childDiff = 1
        assertEquals(window1.hWeight, 6)
        assertEquals(window2.hWeight, 3)
        assertEquals(window3.hWeight, 3)
    }

    @Test func testWidthAdd_skipsTombstones() async {
        var window1: Window!
        var window2: Window!
        var window3: Window!
        var invisibleWindow: Window!
        var deadContainer: TilingContainer!
        Workspace.get(byName: name).rootTilingContainer.apply {
            window1 = TestWindow.new(id: 1, parent: $0, adaptiveWeight: 4)
            invisibleWindow = TestWindow.new(id: 2, parent: $0, adaptiveWeight: 4).apply { $0.lifeStatus = .invisible }
            window2 = TestWindow.new(id: 3, parent: $0, adaptiveWeight: 4)
            deadContainer = TilingContainer.newVTiles(parent: $0, adaptiveWeight: 4).apply {
                TestWindow.new(id: 4, parent: $0).lifeStatus = .dead
                $0.lifeStatus = .deadOrInvisible
            }
            window3 = TestWindow.new(id: 5, parent: $0, adaptiveWeight: 4)
        }
        _ = window1.focusWindow()

        await parseCommand("resize width +2").cmdOrDie.run(.defaultEnv, .emptyStdin)
        // diff = +2, childDiff = 2 / (3 visible - 1) = 1
        assertEquals(window1.hWeight, 6)
        assertEquals(window2.hWeight, 3)
        assertEquals(window3.hWeight, 3)
        assertEquals(invisibleWindow.hWeight, 4)
        assertEquals(deadContainer.hWeight, 4)
    }

    @Test func testWidthAdd_parentIsMustBeFlattened_resizesInAliveAncestor() async {
        var window1: Window!
        var window2: Window!
        var window3: Window!
        var mustBeFlattened: TilingContainer!
        Workspace.get(byName: name).rootTilingContainer.apply {
            window1 = TestWindow.new(id: 1, parent: $0, adaptiveWeight: 4)
            mustBeFlattened = TilingContainer.newHTiles(parent: $0, adaptiveWeight: 4).apply {
                TestWindow.new(id: 2, parent: $0, adaptiveWeight: 4).lifeStatus = .dead
                window2 = TestWindow.new(id: 3, parent: $0, adaptiveWeight: 4)
                $0.lifeStatus = .mustBeFlattened
            }
            window3 = TestWindow.new(id: 4, parent: $0, adaptiveWeight: 4)
        }
        _ = window2.focusWindow()

        let result = await parseCommand("resize width +2").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        // diff = +2 applied to the mustBeFlattened container in the root, childDiff = 2 / (3 visible - 1) = 1
        assertEquals(mustBeFlattened.hWeight, 6)
        assertEquals(window1.hWeight, 3)
        assertEquals(window3.hWeight, 3)
        assertEquals(window2.hWeight, 4)
    }

    @Test func testSingleInhabitedChildParent_failsCleanly() async {
        var window1: Window!
        var invisibleWindow: Window!
        Workspace.get(byName: name).rootTilingContainer.apply {
            window1 = TestWindow.new(id: 1, parent: $0, adaptiveWeight: 4)
            invisibleWindow = TestWindow.new(id: 2, parent: $0, adaptiveWeight: 4).apply { $0.lifeStatus = .invisible }
        }
        _ = window1.focusWindow()

        let result = await parseCommand("resize width +2").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 2)
        assertEquals(window1.hWeight, 4)
        assertEquals(invisibleWindow.hWeight, 4)
    }

    @Test func testHeight_climbsToVerticalAncestor() async {
        // Root is horizontal; height must locate the nested vertical tile container.
        var window1: Window!
        var window2: Window!
        Workspace.get(byName: name).rootTilingContainer.apply {
            TestWindow.new(id: 0, parent: $0)
            TilingContainer.newVTiles(parent: $0, adaptiveWeight: 1).apply {
                window1 = TestWindow.new(id: 1, parent: $0, adaptiveWeight: 4)
                window2 = TestWindow.new(id: 2, parent: $0, adaptiveWeight: 4)
            }
        }
        _ = window1.focusWindow()

        await parseCommand("resize height +2").cmdOrDie.run(.defaultEnv, .emptyStdin)
        // diff = +2, childDiff = 2 / (2 - 1) = 2
        assertEquals(window1.vWeight, 6)
        assertEquals(window2.vWeight, 2)
    }

    @Test func testSmart_usesImmediateParentOrientation() async {
        // .smart resizes along the immediate tile container's axis, even when an ancestor
        // would also qualify.
        var window1: Window!
        var window2: Window!
        var sibling: Window!
        Workspace.get(byName: name).rootTilingContainer.apply {
            TilingContainer.newVTiles(parent: $0, adaptiveWeight: 4).apply {
                window1 = TestWindow.new(id: 1, parent: $0, adaptiveWeight: 4)
                window2 = TestWindow.new(id: 2, parent: $0, adaptiveWeight: 4)
            }
            sibling = TestWindow.new(id: 3, parent: $0, adaptiveWeight: 4)
        }
        _ = window1.focusWindow()

        await parseCommand("resize smart +2").cmdOrDie.run(.defaultEnv, .emptyStdin)
        // immediate parent is vertical; resize is along .v
        assertEquals(window1.vWeight, 6)
        assertEquals(window2.vWeight, 2)
        // The horizontal sibling at the root is untouched.
        assertEquals(sibling.hWeight, 4)
    }

    @Test func testSmartOpposite_resizesAncestorContainer() async {
        // .smart-opposite resolves to the opposite axis (.h here) and climbs to the
        // ancestor tile container with that orientation. That ancestor's child — the
        // intermediate vertical container — is the node that gets resized.
        var verticalContainer: TilingContainer!
        var sibling: Window!
        var inner: Window!
        Workspace.get(byName: name).rootTilingContainer.apply {
            verticalContainer = TilingContainer.newVTiles(parent: $0, adaptiveWeight: 4).apply {
                inner = TestWindow.new(id: 1, parent: $0)
                TestWindow.new(id: 2, parent: $0)
            }
            sibling = TestWindow.new(id: 3, parent: $0, adaptiveWeight: 4)
        }
        _ = inner.focusWindow()

        await parseCommand("resize smart-opposite +2").cmdOrDie.run(.defaultEnv, .emptyStdin)
        // diff = +2 along .h; root has 2 children, childDiff = 2
        assertEquals(verticalContainer.hWeight, 6)
        assertEquals(sibling.hWeight, 2)
    }

    @Test func testHeight_noVerticalAncestor_returnsFail() async {
        // Root is horizontal; with no vertical container present, height has nothing to resize.
        Workspace.get(byName: name).rootTilingContainer.apply {
            assertEquals(TestWindow.new(id: 1, parent: $0).focusWindow(), true)
            TestWindow.new(id: 2, parent: $0)
        }

        let result = await parseCommand("resize height +2").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 2)
    }

    @Test func testSingleChildParent_failsCleanly() async {
        // The root has only one tiling child; dividing the diff across 0 siblings must fail.
        Workspace.get(byName: name).rootTilingContainer.apply {
            assertEquals(TestWindow.new(id: 1, parent: $0, adaptiveWeight: 4).focusWindow(), true)
        }

        let result = await parseCommand("resize width +2").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 2)
    }

    @Test func testFloating_smartGrowsBothSidesFromTheCentre() async throws {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: Rect(topLeftX: 500, topLeftY: 300, width: 400, height: 300))
        _ = window.focusWindow()

        let result = await parseCommand("resize smart +50").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        let rect = try #require(try await window.getAxRect(.nonCancellable))
        assertEquals(rect.size, CGSize(width: 450, height: 350))
        assertEquals(rect.center, Point(x: 700, y: 450))
        assertEquals(window.lastFloatingSize, CGSize(width: 450, height: 350))
    }

    @Test func overlappingFloatingResizesKeepEveryPressAndTheChosenPopupSize() async throws {
        let appId = try #require(TestApp.shared.rawAppBundleId)
        config.scratchpads["resize"] = Scratchpad(appId: appId, widthPercent: 51, heightPercent: 59)
        defer { forgetChosenScratchpadSize("resize") }
        let workspace = Workspace.get(byName: name)
        let start = Rect(topLeftX: 424, topLeftY: 255, width: 881, height: 640)
        let window = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: start)
        _ = window.focusWindow()
        window.beforeRectReply = { await Task.yield() }
        window.beforeSizeReply = { await Task.yield() }
        let grow = ResizeCommand(args: ResizeCmdArgs(rawArgs: [], dimension: .smart, units: .add(50)))
        await withTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 5 {
                group.addTask { @Sendable @MainActor in
                    let result = await grow.run(.defaultEnv, CmdIoImpl.emptyStdinIgnoringOut)
                    #expect(result.rawValue == 0)
                }
            }
        }
        let rect = try #require(try await window.getAxRect(.nonCancellable))
        #expect(rect == Rect(topLeftX: 299, topLeftY: 130, width: 1131, height: 890))
        #expect(window.lastFloatingSize == rect.size)
        let chosen = config.scratchpads["resize"]?.withSize(rect.size, monitorVisibleRect: workspace.workspaceMonitorInfo.visibleRect)
        #expect(scratchpadWithChosenSize("resize") == chosen)
    }

    @Test func resizeUsesTheFirstReliableMeasurementAndCancelsTheOther() async {
        let wanted = CGSize(width: 500, height: 400)
        let clamped = CGSize(width: 520, height: 400)
        let (began, start) = AsyncStream<Void>.makeStream()
        let observed = await firstResizeMeasurement(preferObservation: false) {
            start.yield()
            try? await Task.sleep(for: .seconds(2))
            #expect(Task.isCancelled)
            return nil
        } observation: {
            var events = began.makeAsyncIterator()
            await events.next()
            return wanted
        }
        #expect(observed == wanted)
        let measured = await firstResizeMeasurement(preferObservation: true) { clamped } observation: { nil }
        #expect(measured == clamped)
        let repeated = await firstResizeMeasurement(preferObservation: true) {
            Issue.record("Started another slow AX read despite a matching live frame")
            return nil
        } observation: { wanted }
        #expect(repeated == wanted)
    }

    @Test func windowLeavingItsWorkspaceDuringInitialReadIsNotResized() async throws {
        let start = Rect(topLeftX: 500, topLeftY: 300, width: 400, height: 300)
        let window = TestWindow.new(id: 1, parent: Workspace.get(byName: name).floatingWindowsContainer, rect: start)
        _ = window.focusWindow()
        window.beforeRectReply = { [weak window] in
            _ = window?.bindAsFloatingWindow(to: Workspace.get(byName: "other"))
        }
        let grow = ResizeCommand(args: ResizeCmdArgs(rawArgs: [], dimension: .smart, units: .add(50)))
        _ = await grow.run(.defaultEnv, CmdIoImpl.emptyStdinIgnoringOut)
        window.beforeRectReply = nil
        #expect(try await window.getAxRect(.nonCancellable) == start)
        #expect(window.lastFloatingSize == nil)
    }

    @Test func aLateSizeReplyCannotRecenterAClosedWindow() async throws {
        let start = Rect(topLeftX: 500, topLeftY: 300, width: 400, height: 300)
        let window = TestWindow.new(id: 1, parent: Workspace.get(byName: name).floatingWindowsContainer, rect: start)
        _ = window.focusWindow()
        window.minSizeForTests = CGSize(width: 380, height: 200)
        window.beforeSizeReply = { [weak window] in window?.closeAxWindow() }
        let shrink = ResizeCommand(args: ResizeCmdArgs(rawArgs: [], dimension: .width, units: .subtract(100)))
        _ = await shrink.run(.defaultEnv, CmdIoImpl.emptyStdinIgnoringOut)
        #expect(try await window.getAxRect(.nonCancellable)?.topLeftX == 550)
        #expect(window.lastFloatingSize == nil)
    }

    @Test func testFloating_widthOnlyShrinks() async throws {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: Rect(topLeftX: 500, topLeftY: 300, width: 400, height: 300))
        _ = window.focusWindow()

        await parseCommand("resize width -100").cmdOrDie.run(.defaultEnv, .emptyStdin)
        let rect = try #require(try await window.getAxRect(.nonCancellable))
        assertEquals(rect.topLeftCorner, Point(x: 550, y: 300))
        assertEquals(rect.size, CGSize(width: 300, height: 300))
    }

    @Test func testFloating_appKeepsItsMinimumSize() async throws {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: Rect(topLeftX: 500, topLeftY: 300, width: 600, height: 300))
        window.minSizeForTests = CGSize(width: 600, height: 200)
        _ = window.focusWindow()

        for _ in 0 ..< 3 {
            await parseCommand("resize width -100").cmdOrDie.run(.defaultEnv, .emptyStdin)
        }
        let rect = try #require(try await window.getAxRect(.nonCancellable))
        assertEquals(rect.topLeftCorner, Point(x: 500, y: 300)) // Doesn't walk across the screen
        assertEquals(rect.size, CGSize(width: 600, height: 300))
        assertEquals(window.lastFloatingSize, CGSize(width: 600, height: 300))
    }

    @Test func testFloating_staysOnScreen() async throws {
        let workspace = Workspace.get(byName: name)
        let area = workspace.workspaceMonitorInfo.visibleRectPaddedByOuterGaps
        let window = TestWindow.new(
            id: 1,
            parent: workspace.floatingWindowsContainer,
            rect: Rect(topLeftX: area.minX, topLeftY: area.minY, width: 400, height: 300),
        )
        _ = window.focusWindow()

        await parseCommand("resize smart +100").cmdOrDie.run(.defaultEnv, .emptyStdin)
        var rect = try #require(try await window.getAxRect(.nonCancellable))
        assertEquals(rect.topLeftCorner, area.topLeftCorner)
        assertEquals(rect.size, CGSize(width: 500, height: 400))

        await parseCommand("resize smart 100000").cmdOrDie.run(.defaultEnv, .emptyStdin)
        rect = try #require(try await window.getAxRect(.nonCancellable))
        assertEquals(rect.topLeftCorner, area.topLeftCorner)
        assertEquals(rect.size, area.size) // No bigger than the screen

        await parseCommand("resize smart 1").cmdOrDie.run(.defaultEnv, .emptyStdin)
        rect = try #require(try await window.getAxRect(.nonCancellable))
        assertEquals(rect.size, CGSize(width: 120, height: 120)) // Still big enough to grab
    }

    @Test func testPinnedWindowResizesLikeFloating() async throws {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        TestWindow.new(id: 2, parent: workspace.rootTilingContainer)
        _ = window.focusWindow()
        await parseCommand("sticky on").cmdOrDie.run(.defaultEnv, .emptyStdin)
        window.setAxFrame(Point(x: 500, y: 300), CGSize(width: 400, height: 300))

        let result = await parseCommand("resize smart +50").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        assertEquals(try await window.getAxRect(.nonCancellable)?.size, CGSize(width: 450, height: 350))
    }
}
