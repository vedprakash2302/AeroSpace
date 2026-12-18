@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct ScratchpadTest {
    init() {
        setUpWorkspacesForTests()
        forgetStalePopupWindows() // Of the windows of other tests
    }

    @Test func testParseConfig() {
        let result = parseConfig(
            """
            config-version = 2
            [scratchpad.notes]
            app-id = 'com.apple.Notes'
            [scratchpad.chat]
            app-id = 'net.whatsapp.WhatsApp'
            width-percent = 50
            height-percent = 60
            """,
        )
        assertEquals(result.errors, [])
        assertEquals(result.config.scratchpads, [
            "notes": Scratchpad(appId: "com.apple.Notes", widthPercent: 70, heightPercent: 80),
            "chat": Scratchpad(appId: "net.whatsapp.WhatsApp", widthPercent: 50, heightPercent: 60),
        ])
    }

    @Test func testParseConfigErrors() {
        let result = parseConfig(
            """
            config-version = 2
            [scratchpad.no-app]
            width-percent = 50
            [scratchpad.a]
            app-id = 'com.apple.Notes'
            [scratchpad.b]
            app-id = 'com.apple.Notes'
            [scratchpad.too-big]
            app-id = 'com.apple.Safari'
            height-percent = 120
            [scratchpad.typo]
            app-id = 'com.apple.Mail'
            widht-percent = 10
            """,
        )
        assertEquals(result.strErrors.sorted(), [
            "[ERROR] scratchpad.b.app-id: The app is already used by another scratchpad",
            "[ERROR] scratchpad.no-app: 'app-id' is mandatory",
            "[ERROR] scratchpad.too-big.height-percent: Must be in [10, 100] range",
            "[ERROR] scratchpad.typo.widht-percent: Unknown key",
        ])
    }

    @Test func testFrameIsCenteredOnTheMonitor() {
        let laptop = Rect(topLeftX: 0, topLeftY: 25, width: 1728, height: 1092)
        let frame = scratchpadFrame(Scratchpad(appId: "x", widthPercent: 50, heightPercent: 50), monitorVisibleRect: laptop)
        assertEquals(frame.topLeftCorner, Point(x: 432, y: 298))
        assertEquals(frame.size.width, 864)
        assertEquals(frame.size.height, 546)
    }

    @Test func testResizedPopupKeepsItsSizeInPercents() {
        let laptop = Rect(topLeftX: 0, topLeftY: 25, width: 1728, height: 1092)
        let pad = Scratchpad(appId: "x", widthPercent: 80, heightPercent: 80)
        // Summoned at its own size, nothing changes
        assertEquals(pad.withSize(scratchpadFrame(pad, monitorVisibleRect: laptop).size, monitorVisibleRect: laptop), pad)

        let bigger = pad.withSize(CGSize(width: 1555, height: 1000), monitorVisibleRect: laptop)
        assertEquals(bigger.widthPercent, 90)
        assertEquals(bigger.heightPercent, 92)
        assertEquals(scratchpadFrame(bigger, monitorVisibleRect: laptop).size.width, 1555)

        let tiny = pad.withSize(CGSize(width: 50, height: 3000), monitorVisibleRect: laptop)
        assertEquals(tiny.widthPercent, 10) // What the config allows
        assertEquals(tiny.heightPercent, 100)
    }

    @Test func testOnlyTheSizeThatTheUserChoseIsRemembered() {
        let appId = TestApp.shared.rawAppBundleId
        config.scratchpads["notes"] = Scratchpad(appId: appId!, widthPercent: 80, heightPercent: 80)
        forgetChosenScratchpadSize("notes")
        let workspace = Workspace.get(byName: "a")
        let window = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        // The test monitor is 1920 x 1080. The app keeps the window taller than asked, at 972, which isn't a choice
        onWindowResizedByUser(window, to: CGSize(width: 960, height: 972), height: false)
        rememberScratchpadSize(appId: appId)
        assertEquals(config.scratchpads["notes"], Scratchpad(appId: appId!, widthPercent: 50, heightPercent: 80))

        // Remembered once
        config.scratchpads["notes"] = Scratchpad(appId: appId!, widthPercent: 80, heightPercent: 80)
        rememberScratchpadSize(appId: appId)
        assertEquals(config.scratchpads["notes"]?.widthPercent, 80)

        // Another window of the app is summoned, e.g. a new one: the choice stays
        onWindowResizedByUser(window, to: CGSize(width: 960, height: 540))
        summonScratchpadWindow(TestWindow.new(id: 2, parent: workspace.rootTilingContainer), config.scratchpads["notes"]!, to: workspace)
        assertEquals(scratchpadWithChosenSize("notes"), Scratchpad(appId: appId!, widthPercent: 50, heightPercent: 50))

        // The size is set in the config, e.g. in the window panel, from the size with the choice
        forgetChosenScratchpadSize("notes")
        rememberScratchpadSize(appId: appId)
        assertEquals(config.scratchpads["notes"]?.widthPercent, 80)

        // The pop-up is another app's now
        onWindowResizedByUser(window, to: CGSize(width: 960, height: 540))
        config.scratchpads["notes"] = Scratchpad(appId: "other", widthPercent: 80, heightPercent: 80)
        assertEquals(scratchpadWithChosenSize("notes")?.widthPercent, 80)
    }

    @Test func testPopupResizedWithTheMouseStaysWhereItIs() async throws {
        let (window, appId) = shownPopupForMouseTests()
        var size = CGSize(width: 960, height: 540)
        onLeftMouseDown(size: { _ in size })
        size = CGSize(width: 760, height: 540) // The right edge is dragged
        window.setAxFrame(nil, size)
        onWindowResizeNotification(window)
        let gesture = try #require(takePopupMouseGesture())
        await finishPopupMouseGesture(gesture, size: { _ in size }, delay: .zero)

        // Not centered: the user can center it, e.g. with `center`
        assertEquals(try await window.getAxRect(.nonCancellable)?.topLeftCorner, Point(x: 480, y: 270))
        assertEquals(scratchpadWithChosenSize("notes"), Scratchpad(appId: appId, widthPercent: 40, heightPercent: 50))
        // Only the width was dragged. The height is the config's, whatever size the app keeps the window at
        config.scratchpads["notes"]?.heightPercent = 80
        assertEquals(scratchpadWithChosenSize("notes")?.heightPercent, 80)
    }

    @Test func testPopupComesBackWhereItWas() {
        let area = Rect(topLeftX: 0, topLeftY: 25, width: 1920, height: 1055)
        let rect = Rect(topLeftX: 100, topLeftY: 200, width: 800, height: 600)
        // On the same monitor: as it was
        let kept = keptPopupFrame(rect, from: area, in: area)
        assertEquals(kept.topLeftCorner, rect.topLeftCorner)
        assertEquals(kept.size, rect.size)
        // On another monitor: at the same place relative to it
        let other = Rect(topLeftX: 1920, topLeftY: 0, width: 3840, height: 2110)
        let moved = keptPopupFrame(rect, from: area, in: other)
        assertEquals(moved.topLeftCorner, Point(x: 2120, y: 350))
        assertEquals(moved.size, CGSize(width: 1600, height: 1200))
        // Partly off the screen: inside it
        let off = keptPopupFrame(Rect(topLeftX: 1500, topLeftY: -50, width: 800, height: 2000), from: area, in: area)
        assertEquals(off.topLeftCorner, Point(x: 1120, y: 25))
        assertEquals(off.size, CGSize(width: 800, height: 1055))
    }

    @Test func testWhereAPopupIsShown() {
        let appId = TestApp.shared.rawAppBundleId!
        config.scratchpads["notes"] = Scratchpad(appId: appId, widthPercent: 50, heightPercent: 50)
        forgetChosenScratchpadSize("notes")
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer)
        func frame(_ window: Window) -> PopupFrame { popupFrameToShow(window, "notes", config.scratchpads["notes"]!, asked: .kept) }

        // Not shown as a pop-up yet, e.g. the app was just made one in Settings: in the middle, at its size from the config
        assertEquals(frame(window), .configured)
        summonScratchpadWindow(window, config.scratchpads["notes"]!, to: workspace)
        // Where it was, at the size it had
        assertEquals(frame(window), .kept)

        // The size is set in Settings, or in the config file: at that size
        config.scratchpads["notes"]?.widthPercent = 80
        assertEquals(frame(window), .resized)
        let other = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer)
        summonScratchpadWindow(other, config.scratchpads["notes"]!, to: workspace)
        assertEquals(frame(window), .resized) // Another window of the app doesn't take the change for it
        summonScratchpadWindow(window, config.scratchpads["notes"]!, to: workspace)
        assertEquals(frame(window), .kept)

        // Resized by the user, and saved when hidden: it's at that size already. The test monitor is 1920 x 1080
        onWindowResizedByUser(window, to: CGSize(width: 960, height: 540))
        rememberScratchpadSize(appId: appId)
        assertEquals(config.scratchpads["notes"]?.widthPercent, 50)
        assertEquals(frame(window), .kept)

        // The app stops being a pop-up, and is made one again
        let pad = config.scratchpads["notes"]!
        config.scratchpads["notes"] = nil
        forgetStalePopupWindows()
        config.scratchpads["notes"] = pad
        assertEquals(frame(window), .configured)
    }

    @Test func testPopupActivatedOnItsWorkspaceIsPlacedTheFirstTime() {
        let appId = TestApp.shared.rawAppBundleId!
        config.scratchpads["notes"] = Scratchpad(appId: appId, widthPercent: 50, heightPercent: 50)
        forgetChosenScratchpadSize("notes")
        // E.g. the app was just made a pop-up in Settings, and its icon in the Dock is clicked
        let window = TestWindow.new(id: 1, parent: Workspace.get(byName: name).floatingWindowsContainer)
        _ = window.focusWindow()
        onNativeFocusChangedForScratchpads(from: nil, to: window)
        assertEquals(popupFrameToShow(window, "notes", config.scratchpads["notes"]!, asked: .kept), .kept) // It was placed

        // Its size is set in Settings meanwhile
        config.scratchpads["notes"]?.widthPercent = 80
        onNativeFocusChangedForScratchpads(from: nil, to: window)
        assertEquals(popupFrameToShow(window, "notes", config.scratchpads["notes"]!, asked: .kept), .kept)
    }

    @Test func testPopupResizedInThePanelKeepsItsMiddle() {
        let area = Rect(topLeftX: 0, topLeftY: 0, width: 1920, height: 1080)
        let resized = resizedPopupFrame(Rect(topLeftX: 100, topLeftY: 200, width: 800, height: 600), to: CGSize(width: 1000, height: 400), in: area)
        assertEquals(resized.topLeftCorner, Point(x: 0, y: 300))
        assertEquals(resized.size, CGSize(width: 1000, height: 400))
    }

    @Test func testPopupMovedWithTheMouseStaysWhereItIs() async throws {
        let (window, _) = shownPopupForMouseTests()
        let size = CGSize(width: 960, height: 540)
        onLeftMouseDown(size: { _ in size })
        window.setAxFrame(Point(x: 100, y: 100), nil) // Dragged by the title bar
        let gesture = try #require(takePopupMouseGesture())
        await finishPopupMouseGesture(gesture, size: { _ in size }, delay: .zero)

        assertEquals(try await window.getAxRect(.nonCancellable)?.topLeftCorner, Point(x: 100, y: 100))
    }

    @Test func testNextPressOfTheMouseButtonTakesOverThePopup() async throws {
        let (window, _) = shownPopupForMouseTests()
        var size = CGSize(width: 960, height: 540)
        onLeftMouseDown(size: { _ in size })
        size = CGSize(width: 760, height: 540)
        window.setAxFrame(Point(x: 100, y: 100), size)
        onWindowResizeNotification(window)
        let gesture = try #require(takePopupMouseGesture())
        onLeftMouseDown(size: { _ in size }) // Grabbed again before the end of the resize is handled
        await finishPopupMouseGesture(gesture, size: { _ in size }, delay: .zero)

        assertEquals(try await window.getAxRect(.nonCancellable)?.topLeftCorner, Point(x: 100, y: 100))
        assertEquals(scratchpadWithChosenSize("notes")?.widthPercent, 40) // The size is still the one chosen
    }

    @Test func testClickInMissionControlIsntAResize() async throws {
        let (window, _) = shownPopupForMouseTests()
        // The window server tells the size of the window's thumbnail, but the app doesn't say that the window was resized
        onLeftMouseDown(size: { _ in CGSize(width: 242, height: 173) })
        let gesture = try #require(takePopupMouseGesture())
        await finishPopupMouseGesture(gesture, size: { _ in CGSize(width: 960, height: 540) }, delay: .zero)

        let rect = try #require(try await window.getAxRect(.nonCancellable))
        assertEquals(rect.topLeftCorner, Point(x: 480, y: 270))
        assertEquals(rect.size, CGSize(width: 960, height: 540))
        assertEquals(scratchpadWithChosenSize("notes")?.widthPercent, 50)
    }

    @Test func testPopupsArentTouchedWhileAeroSpaceIsDisabled() {
        _ = shownPopupForMouseTests()
        TrayMenuModel.shared.isEnabled = false
        defer { TrayMenuModel.shared.isEnabled = true }
        onLeftMouseDown(size: { _ in CGSize(width: 960, height: 540) })
        #expect(takePopupMouseGesture() == nil)
    }

    @Test func testMouseOnAnotherWindowIsntAboutPopups() {
        let window = TestWindow.new(id: 1, parent: Workspace.get(byName: name).floatingWindowsContainer)
        _ = window.focusWindow()
        onLeftMouseDown(size: { _ in CGSize(width: 100, height: 100) })
        #expect(takePopupMouseGesture() == nil)
    }

    private func shownPopupForMouseTests() -> (TestWindow, String) {
        let appId = TestApp.shared.rawAppBundleId!
        config.scratchpads["notes"] = Scratchpad(appId: appId, widthPercent: 50, heightPercent: 50)
        forgetChosenScratchpadSize("notes")
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: Rect(topLeftX: 480, topLeftY: 270, width: 960, height: 540))
        _ = window.focusWindow()
        return (window, appId)
    }

    @Test func testScratchpadWindowLeavesTilingAndItsWorkspace() {
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let tiled = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer)
        TestWindow.new(id: 2, parent: workspaceA.rootTilingContainer)
        tiled.isSticky = true

        moveScratchpadWindow(tiled, to: workspaceB)

        assertEquals(tiled.nodeWorkspace, workspaceB)
        #expect(tiled.isFloating)
        #expect(!tiled.isSticky)
        assertEquals(workspaceA.rootTilingContainer.layoutDescription, .h_tiles([.window(2)]))
    }

    @Test func testParseCommand() {
        #expect(parseCommand("scratchpad").errorOrNil != nil)
        #expect(parseCommand("scratchpad notes").errorOrNil == nil)
    }

    @Test func testScratchpadNamesAreAvailableForShellCompletion() async {
        config.scratchpads = ["notes": Scratchpad(appId: "com.apple.Notes")]
        let result = await parseCommand("config --get scratchpad --keys").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.stdout, ["notes"])
        let appId = await parseCommand("config --get scratchpad.notes.app-id").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(appId.stdout, ["com.apple.Notes"])
    }

    @Test func testIsScratchpadBundleId() {
        let pads = ["notes": Scratchpad(appId: "com.apple.Notes")]
        #expect(isScratchpadBundleId("com.apple.Notes", in: pads))
        #expect(!isScratchpadBundleId("com.apple.Safari", in: pads))
        #expect(!isScratchpadBundleId(nil, in: pads))
    }

    @Test func testActionForWindowOnInvisibleWorkspace() {
        // Hidden app under automatically-unhide-macos-hidden-apps = true stays out of MacosHiddenAppsWindowsContainer:
        // must still be skipped so Chromium isn't sent corner coordinates that it clamps onto the screen
        assertEquals(
            actionForWindowOnInvisibleWorkspace(
                isInHiddenAppsContainer: false,
                isAppHidden: true,
                isScratchpad: true,
                isFocusedApp: false,
            ),
            .skip,
        )
        assertEquals(
            actionForWindowOnInvisibleWorkspace(
                isInHiddenAppsContainer: true,
                isAppHidden: false,
                isScratchpad: false,
                isFocusedApp: false,
            ),
            .skip,
        )
        // Unhidden pop-up on an invisible workspace is hidden via nsApp.hide(), never corner-hidden
        assertEquals(
            actionForWindowOnInvisibleWorkspace(
                isInHiddenAppsContainer: false,
                isAppHidden: false,
                isScratchpad: true,
                isFocusedApp: false,
            ),
            .hidePopupApp,
        )
        // Focused pop-up app is skipped (never corner-hidden, never hidden while in use)
        assertEquals(
            actionForWindowOnInvisibleWorkspace(
                isInHiddenAppsContainer: false,
                isAppHidden: false,
                isScratchpad: true,
                isFocusedApp: true,
            ),
            .skip,
        )
        // Normal window on an invisible workspace is corner-hidden
        assertEquals(
            actionForWindowOnInvisibleWorkspace(
                isInHiddenAppsContainer: false,
                isAppHidden: false,
                isScratchpad: false,
                isFocusedApp: false,
            ),
            .hideInCorner,
        )
    }

    @Test func testSummonScratchpadMovesSiblingWindowsTogether() {
        let scratchpad = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        config.scratchpads["edge"] = scratchpad
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let edge1 = TestWindow.new(id: 1, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let edge2 = TestWindow.new(id: 2, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let edgeFullscreen = TestWindow.new(id: 3, parent: workspaceA.macOsNativeFullscreenWindowsContainer, app: .shared)
        let other = TestWindow.new(id: 4, parent: workspaceA.rootTilingContainer, app: .other)

        summonScratchpadWindow(edge1, scratchpad, to: workspaceB)
        assertEquals(edge1.nodeWorkspace, workspaceB)
        assertEquals(edge2.nodeWorkspace, workspaceB)
        #expect(edge1.parent === workspaceB.floatingWindowsContainer)
        #expect(edge2.parent === workspaceB.floatingWindowsContainer)
        // Summoned window remains the most recent child in the floating container
        assertEquals(workspaceB.floatingWindowsContainer.mostRecentChild, edge1)
        // Native fullscreen siblings and other apps are untouched
        #expect(edgeFullscreen.parent === workspaceA.macOsNativeFullscreenWindowsContainer)
        assertEquals(other.nodeWorkspace, workspaceA)
    }

    @Test func testBackgroundDetectedPopupIsHiddenUnlessJustLaunched() {
        #expect(shouldHideDetectedPopup(isStartup: false, isActive: false, wasJustLaunched: false))
        #expect(!shouldHideDetectedPopup(isStartup: false, isActive: true, wasJustLaunched: false))
        #expect(!shouldHideDetectedPopup(isStartup: false, isActive: false, wasJustLaunched: true))
        #expect(shouldHideDetectedPopup(isStartup: true, isActive: false, wasJustLaunched: true))

        let t0 = ContinuousClock.now
        markScratchpadAppLaunched("com.example.pad", now: t0)
        // Launch intent persists across multiple restored windows until cleared or expired
        #expect(isRecentlyLaunchedScratchpadApp("com.example.pad", now: t0 + .seconds(2)))
        #expect(isRecentlyLaunchedScratchpadApp("com.example.pad", now: t0 + .seconds(3)))
        clearRecentlyLaunchedScratchpadApp("com.example.pad")
        #expect(!isRecentlyLaunchedScratchpadApp("com.example.pad", now: t0 + .seconds(4)))

        markScratchpadAppLaunched("com.example.pad", now: t0)
        #expect(!isRecentlyLaunchedScratchpadApp("com.example.pad", now: t0 + .seconds(11))) // Expired
    }

    @Test func testFallbackFocusAfterHidingActivePopupOnEmptyWorkspaceIsIgnoredAcrossNilAndOutgoingApp() {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let outgoingPopup = TestWindow.new(id: 1, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let fallback1 = TestWindow.new(id: 2, parent: workspaceA.rootTilingContainer, app: .other)
        let fallback2 = TestWindow.new(id: 3, parent: workspaceA.rootTilingContainer, app: .other)
        _ = workspaceB.focusWorkspace() // Empty workspace B is focused
        assertEquals(globalFocus.workspace, workspaceB)

        let t0 = ContinuousClock.now
        suppressFallbackActivationAfterPopupHide(hiddenPids: [TestApp.shared.pid], expectedFocusWindowId: nil, now: t0)
        defer { clearSuppressedFallbackAfterPopupHide() }

        // Outgoing pop-up and transient nil samples do not consume suppression
        updateFocusCache(outgoingPopup, now: t0 + .milliseconds(10))
        assertEquals(globalFocus.workspace, workspaceB)
        updateFocusCache(nil, now: t0 + .milliseconds(15))
        assertEquals(globalFocus.workspace, workspaceB)

        // macOS then activates fallback1 on workspace A when the active pop-up finishes hiding
        updateFocusCache(fallback1, now: t0 + .milliseconds(25))
        assertEquals(globalFocus.workspace, workspaceB)
        #expect(isKnownNativeFocused(fallback1))

        // Later explicit activation of another window works normally (one-shot was consumed)
        updateFocusCache(fallback2, now: t0 + .milliseconds(40))
        assertEquals(globalFocus.workspace, workspaceA)
        assertEquals(globalFocus.windowOrNil, fallback2)
    }

    @Test func testTransientFallbackDuringWorkspaceSwitchIsIgnored() {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let outgoingPopup = TestWindow.new(id: 1, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let fallback = TestWindow.new(id: 2, parent: workspaceA.rootTilingContainer, app: .other)
        let expected = TestWindow.new(id: 3, parent: workspaceB.rootTilingContainer, app: .other)
        _ = expected.focusWindow() // Workspace B is visible and focused, A is invisible
        assertEquals(globalFocus.workspace, workspaceB)

        let t0 = ContinuousClock.now
        suppressFallbackActivationAfterPopupHide(hiddenPids: [TestApp.shared.pid], expectedFocusWindowId: expected.windowId, now: t0)
        defer { clearSuppressedFallbackAfterPopupHide() }

        // Outgoing pop-up, nil, and fallback activation while expected window's activation is in flight
        updateFocusCache(outgoingPopup, now: t0 + .milliseconds(10))
        updateFocusCache(nil, now: t0 + .milliseconds(15))
        updateFocusCache(fallback, now: t0 + .milliseconds(20))
        assertEquals(globalFocus.workspace, workspaceB)
        assertEquals(globalFocus.windowOrNil, expected)

        // Expected window activates and clears suppression
        updateFocusCache(expected, now: t0 + .milliseconds(40))
        assertEquals(globalFocus.workspace, workspaceB)
        assertEquals(globalFocus.windowOrNil, expected)

        // Subsequent explicit activation of fallback switches to workspace A
        updateFocusCache(fallback, now: t0 + .milliseconds(60))
        assertEquals(globalFocus.workspace, workspaceA)
        assertEquals(globalFocus.windowOrNil, fallback)
    }

    @Test func testMoveFocusedScratchpadWindowToWorkspaceMovesSiblingsTogether() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let edge1 = TestWindow.new(id: 1, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let edge2 = TestWindow.new(id: 2, parent: workspaceA.floatingWindowsContainer, app: .shared)
        _ = edge1.focusWindow()
        assertEquals(globalFocus.windowOrNil, edge1)

        // Move already-focused pop-up with --focus-follows-window (focused window ID does not change)
        _ = await parseCommand("move-node-to-workspace --focus-follows-window b").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(globalFocus.windowOrNil, edge1)
        assertEquals(globalFocus.workspace, workspaceB)
        assertEquals(edge1.nodeWorkspace, workspaceB)
        assertEquals(edge2.nodeWorkspace, workspaceB)
        assertEquals(workspaceA.allLeafWindowsRecursive.count, 0)

        // Move without --focus-follows-window also moves siblings together
        _ = await parseCommand("move-node-to-workspace c").cmdOrDie.run(.defaultEnv, .emptyStdin)
        let workspaceC = Workspace.get(byName: "c")
        assertEquals(edge1.nodeWorkspace, workspaceC)
        assertEquals(edge2.nodeWorkspace, workspaceC)
        assertEquals(workspaceB.allLeafWindowsRecursive.count, 0)
    }

    @Test func testDismissingPopupOnEmptyWorkspaceKeepsWorkspaceFocusedAcrossFallback() {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let normalOnA = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .other)
        let edge = TestWindow.new(id: 2, parent: workspaceB.floatingWindowsContainer, app: .shared)
        _ = edge.focusWindow()
        assertEquals(globalFocus.workspace, workspaceB)
        assertEquals(globalFocus.windowOrNil, edge)

        let t0 = ContinuousClock.now
        TestApp.shared.isAppHidden = true
        let next = updateFocusAfterDismissingPopup(workspace: workspaceB, dismissedPid: TestApp.shared.pid, wasActive: true, now: t0)
        defer { clearSuppressedFallbackAfterPopupHide() }

        assertEquals(next.workspace, workspaceB)
        assertNil(next.windowOrNil)
        assertEquals(globalFocus.workspace, workspaceB)
        assertNil(globalFocus.windowOrNil)

        // macOS reactivates normalOnA on workspace A as fallback: must not switch back to workspace A
        updateFocusCache(normalOnA, now: t0 + .milliseconds(25))
        assertEquals(globalFocus.workspace, workspaceB)
        assertNil(globalFocus.windowOrNil)
        #expect(isKnownNativeFocused(normalOnA))
    }

    @Test func testShouldHidePopupsOnAppActivation() {
        // Confirmed frontmost regular app (e.g. Finder with 0 windows) dismisses shown pop-ups
        #expect(shouldHidePopupsOnAppActivation(isRegularApp: true, isConfirmedFrontmost: true, isAwaitingExpectedFocus: false))
        // Accessory/background apps (e.g. Spotlight, Aeroman) and stale notifications do not
        #expect(!shouldHidePopupsOnAppActivation(isRegularApp: false, isConfirmedFrontmost: true, isAwaitingExpectedFocus: false))
        #expect(!shouldHidePopupsOnAppActivation(isRegularApp: true, isConfirmedFrontmost: false, isAwaitingExpectedFocus: false))
        #expect(!shouldHidePopupsOnAppActivation(isRegularApp: true, isConfirmedFrontmost: true, isAwaitingExpectedFocus: true))

        let workspaceA = Workspace.get(byName: "a")
        let expected = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .other)
        let t0 = ContinuousClock.now
        suppressFallbackActivationAfterPopupHide(hiddenPids: [TestApp.shared.pid], expectedFocusWindowId: expected.windowId, now: t0)
        defer { clearSuppressedFallbackAfterPopupHide() }

        // Awaiting expected window: transient activation of a third app (pid 9999) is suppressed
        #expect(isAwaitingExpectedFocusAfterPopupHide(forActivatedPid: 9999, now: t0 + .milliseconds(20)))
        // Activation of the expected window's own app is allowed
        #expect(!isAwaitingExpectedFocusAfterPopupHide(forActivatedPid: TestApp.other.pid, now: t0 + .milliseconds(20)))
        // Expired suppression is no longer awaiting
        #expect(!isAwaitingExpectedFocusAfterPopupHide(forActivatedPid: 9999, now: t0 + .milliseconds(600)))
    }

    @Test func testDraggingFocusedPopupToAnotherMonitorKeepsFocusAndMovesSiblings() {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let edge1 = TestWindow.new(id: 1, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let edge2 = TestWindow.new(id: 2, parent: workspaceA.floatingWindowsContainer, app: .shared)
        _ = edge1.focusWindow()
        assertEquals(globalFocus.workspace, workspaceA)
        assertEquals(globalFocus.windowOrNil, edge1)

        // Dragging focused pop-up onto another monitor's workspace moves siblings and keeps focus on the dragged window
        moveFloatingWindow(edge1, to: workspaceB)
        assertEquals(edge1.nodeWorkspace, workspaceB)
        assertEquals(edge2.nodeWorkspace, workspaceB)
        assertEquals(globalFocus.workspace, workspaceB)
        assertEquals(globalFocus.windowOrNil, edge1)
        assertEquals(workspaceA.allLeafWindowsRecursive.count, 0)
    }

    @Test func testWindowlessFallbackAllowsSamePopupToSummonAfterSuppressionExpiry() {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let popup = TestWindow.new(id: 1, parent: workspaceA.floatingWindowsContainer, app: .shared)
        // Start with popup natively focused on A
        updateFocusCache(nil)
        _ = workspaceA.focusWorkspace()
        updateFocusCache(popup)
        assertEquals(globalFocus.workspace, workspaceA)
        assertEquals(globalFocus.windowOrNil, popup)
        #expect(isKnownNativeFocused(popup))

        // Switch to empty workspace B and hide popup
        _ = workspaceB.focusWorkspace()
        assertEquals(globalFocus.workspace, workspaceB)
        let t0 = ContinuousClock.now
        suppressFallbackActivationAfterPopupHide(hiddenPids: [TestApp.shared.pid], expectedFocusWindowId: nil, now: t0)
        defer { clearSuppressedFallbackAfterPopupHide() }

        // macOS falls back to a windowless app (e.g. Finder with 0 windows) during suppression
        updateFocusCache(nil, now: t0 + .milliseconds(20))
        assertEquals(globalFocus.workspace, workspaceB)

        // Later explicit Dock/Cmd-Tab activation of the SAME popup after expiry with no intervening refresh
        updateFocusCache(popup, now: t0 + .milliseconds(600))
        assertEquals(popup.nodeWorkspace, workspaceB)
        assertEquals(globalFocus.workspace, workspaceB)
        assertEquals(globalFocus.windowOrNil, popup)

        // Explicit unhide also clears suppression immediately even before expiry
        _ = workspaceA.focusWorkspace()
        suppressFallbackActivationAfterPopupHide(hiddenPids: [TestApp.shared.pid], expectedFocusWindowId: nil, now: t0)
        clearSuppressedFallback(forUnhiddenPid: TestApp.shared.pid)
        updateFocusCache(popup, now: t0 + .milliseconds(50))
        assertEquals(popup.nodeWorkspace, workspaceA)
        assertEquals(globalFocus.windowOrNil, popup)
    }

    @Test func testExplicitFocusWindowIdFailsForHiddenPopup() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let normal = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .other)
        let popup = TestWindow.new(id: 2, parent: workspaceA.floatingWindowsContainer, app: .shared)
        _ = normal.focusWindow()
        TestApp.shared.isAppHidden = true
        #expect(popup.isHiddenPopup)

        // Must fail rather than returning success as a no-op while leaving `normal` focused
        let result = await parseCommand("focus --window-id \(popup.windowId)").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode, .fail)
        assertEquals(globalFocus.windowOrNil, normal)
        #expect(!popup.focusWindow())

        // Once unhidden, focusing succeeds normally
        TestApp.shared.isAppHidden = false
        #expect(popup.focusWindow())
        assertEquals(globalFocus.windowOrNil, popup)
    }

    @Test func testDraggingManuallyTiledPopupAcrossMonitorsPastSiblingDoesNotCrash() {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let edge1 = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .shared)
        let edge2 = TestWindow.new(id: 2, parent: workspaceB.rootTilingContainer, app: .shared)
        edge2.lastAppliedLayoutPhysicalRect = Rect(topLeftX: 0, topLeftY: 0, width: 1000, height: 800)
        _ = edge1.focusWindow()

        // Dragging past the center of tiled sibling `edge2` on workspace B moves `edge2` to floating first, so
        // computing the insertion slot does not crash with an out-of-bounds index on the emptied tiling container
        moveTilingWindow(edge1, mouseLocation: Point(x: 800, y: 400), to: workspaceB)
        assertEquals(edge1.nodeWorkspace, workspaceB)
        #expect(edge1.parent === workspaceB.rootTilingContainer)
        #expect(edge2.parent === workspaceB.floatingWindowsContainer)
        assertEquals(globalFocus.workspace, workspaceB)
        assertEquals(globalFocus.windowOrNil, edge1)
    }

    @Test func testSlowFallbackFocusSampleAfterPromptActivationIsStillConsumed() {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let fallback1 = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .other)
        let fallback2 = TestWindow.new(id: 2, parent: workspaceA.rootTilingContainer, app: .other)
        _ = workspaceB.focusWorkspace()

        let t0 = ContinuousClock.now
        suppressFallbackActivationAfterPopupHide(hiddenPids: [TestApp.shared.pid], expectedFocusWindowId: nil, now: t0)
        defer { clearSuppressedFallbackAfterPopupHide() }

        // macOS promptly activates fallback1's app at +15ms, but its first AX window query finishes late (+900ms)
        noteAppActivatedForFallbackSuppression(pid: TestApp.other.pid, now: t0 + .milliseconds(15))
        // An intervening timed-out nil AX sample past 500ms must not expire the captured fallback
        updateFocusCache(nil, now: t0 + .milliseconds(600))
        updateFocusCache(fallback1, now: t0 + .milliseconds(900))
        assertEquals(globalFocus.workspace, workspaceB)
        #expect(isKnownNativeFocused(fallback1))

        // A later user activation of another window works normally
        updateFocusCache(fallback2, now: t0 + .milliseconds(950))
        assertEquals(globalFocus.workspace, workspaceA)
        assertEquals(globalFocus.windowOrNil, fallback2)

        // If the user explicitly activates a second app after the fallback, suppression ends immediately
        _ = workspaceB.focusWorkspace()
        suppressFallbackActivationAfterPopupHide(hiddenPids: [TestApp.shared.pid], expectedFocusWindowId: nil, now: t0)
        noteAppActivatedForFallbackSuppression(pid: 8888, now: t0 + .milliseconds(15)) // macOS fallback app
        noteAppActivatedForFallbackSuppression(pid: TestApp.other.pid, now: t0 + .milliseconds(100)) // User switches app
        updateFocusCache(fallback1, now: t0 + .milliseconds(120))
        assertEquals(globalFocus.workspace, workspaceA)
        assertEquals(globalFocus.windowOrNil, fallback1)
    }

    @Test func testDirectionalFocusSkipsHiddenManuallyTiledPopup() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        workspace.rootTilingContainer.changeOrientation(.h)
        let tile1 = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)
        _ = TestWindow.new(id: 2, parent: workspace.rootTilingContainer, app: .shared)
        let tile2 = TestWindow.new(id: 3, parent: workspace.rootTilingContainer, app: .other)
        TestApp.shared.isAppHidden = true
        _ = tile1.focusWindow()

        _ = await parseCommand("focus right").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(globalFocus.windowOrNil, tile2)

        _ = await parseCommand("focus left").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(globalFocus.windowOrNil, tile1)
    }

    @Test func testSlowSameAppFallbackDuringWorkspaceSwitchIsDisambiguatedByWindowId() {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        // Same app (TestApp.other) owns both fallback windowA on outgoing workspace A and destination windowB on B
        let windowA = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .other)
        let windowB = TestWindow.new(id: 2, parent: workspaceB.rootTilingContainer, app: .other)
        _ = windowB.focusWindow()
        assertEquals(globalFocus.workspace, workspaceB)
        assertEquals(globalFocus.windowOrNil, windowB)

        let t0 = ContinuousClock.now
        suppressFallbackActivationAfterPopupHide(hiddenPids: [TestApp.shared.pid], expectedFocusWindowId: windowB.windowId, now: t0)
        defer { clearSuppressedFallbackAfterPopupHide() }

        // macOS reactivates TestApp.other promptly at +15ms with windowA still frontmost while raising windowB is in flight
        noteAppActivatedForFallbackSuppression(pid: TestApp.other.pid, now: t0 + .milliseconds(15))

        // Slow AX query reports windowA at +900ms (past 500ms): must be ignored by window ID without switching back to A
        updateFocusCache(windowA, now: t0 + .milliseconds(900))
        assertEquals(globalFocus.workspace, workspaceB)
        assertEquals(globalFocus.windowOrNil, windowB)

        // Raising windowB completes at +950ms and clears suppression
        updateFocusCache(windowB, now: t0 + .milliseconds(950))
        assertEquals(globalFocus.workspace, workspaceB)
        assertEquals(globalFocus.windowOrNil, windowB)

        // Subsequent explicit focus on windowA switches to workspace A normally
        updateFocusCache(windowA, now: t0 + .milliseconds(1000))
        assertEquals(globalFocus.workspace, workspaceA)
        assertEquals(globalFocus.windowOrNil, windowA)
    }

    @Test func testFindWindowRecursivelySkipsHiddenTiledPopupInAccordion() {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        workspace.rootTilingContainer.layout = .accordion
        let visible = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)
        let hiddenPopup = TestWindow.new(id: 2, parent: workspace.rootTilingContainer, app: .shared)
        hiddenPopup.markAsMostRecentChild()
        TestApp.shared.isAppHidden = true

        let hit = Point(x: 100, y: 100).findWindowRecursively(
            in: workspace.rootTilingContainer,
            virtual: false,
            fullscreenCoversAll: true,
            skipHiddenPopups: true,
        )
        assertEquals(hit, visible)
    }

    @Test func testDismissingPopupReturnsFocusToPreviouslyFocusedTiledWindowOverFloatingWindow() {
        let scratchpad = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        config.scratchpads["edge"] = scratchpad
        let workspace = Workspace.get(byName: "a")
        let floatingOther = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, app: .other)
        let tiledEditor = TestWindow.new(id: 2, parent: workspace.rootTilingContainer, app: .other)
        let popup = TestWindow.new(id: 3, parent: Workspace.get(byName: "b").floatingWindowsContainer, app: .shared)

        // Focus floatingOther then tiledEditor on the same workspace, then summon and focus the pop-up
        // (verifying A->B on the same workspace records B, not A, even before leaving B)
        _ = floatingOther.focusWindow()
        _ = tiledEditor.focusWindow()
        assertEquals(globalFocus.windowOrNil, tiledEditor)
        summonScratchpadWindow(popup, scratchpad, to: workspace)
        // Even if the pop-up is hidden before focusing it (e.g. background hide), workspace.toLiveFocus() picks tiledEditor
        TestApp.shared.isAppHidden = true
        assertEquals(workspace.toLiveFocus().windowOrNil, tiledEditor)
        TestApp.shared.isAppHidden = false
        _ = popup.focusWindow()
        assertEquals(globalFocus.windowOrNil, popup)

        // Dismiss the pop-up: must return focus to tiledEditor, not floatingOther
        TestApp.shared.isAppHidden = true
        let next = updateFocusAfterDismissingPopup(workspace: workspace, dismissedPid: TestApp.shared.pid, wasActive: true)
        assertEquals(next.windowOrNil, tiledEditor)
        assertEquals(globalFocus.windowOrNil, tiledEditor)

        // If tiledEditor is gone, falls back to floatingOther
        tiledEditor.unbindFromParent()
        assertEquals(workspace.toLiveFocus().windowOrNil, floatingOther)
    }

    @Test func testNativeCmdHHideOnEmptyWorkspaceSuppressesFallbackWithoutReinstallingForAeroSpaceHides() {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let normalOnA = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .other)
        let popup = TestWindow.new(id: 2, parent: workspaceB.floatingWindowsContainer, app: .shared)
        _ = popup.focusWindow()
        assertEquals(globalFocus.workspace, workspaceB)
        assertEquals(globalFocus.windowOrNil, popup)

        // Native Cmd-H: even if isAppHidden already flipped to true before the observer runs, storedFocusedWorkspace
        // still identifies workspace B and handleNativePopupHide installs fallback suppression
        let t0 = ContinuousClock.now
        TestApp.shared.isAppHidden = true
        let focusedWs = storedFocusedWorkspace(forPid: TestApp.shared.pid)
        assertEquals(focusedWs, workspaceB)
        let next = handleNativePopupHide(
            pid: TestApp.shared.pid,
            focusedWorkspace: focusedWs,
            wasAlreadyHiddenByAeroSpace: false,
            now: t0,
        )
        assertEquals(next?.workspace, workspaceB)
        assertNil(next?.windowOrNil)

        // macOS fallback activation of normalOnA must not switch back to workspace A
        updateFocusCache(normalOnA, now: t0 + .milliseconds(20))
        assertEquals(globalFocus.workspace, workspaceB)
        assertNil(globalFocus.windowOrNil)

        // For hides AeroSpace already handled (e.g. clicking another app), handleNativePopupHide does not reinstall suppression
        TestApp.shared.isAppHidden = false
        _ = popup.focusWindow()
        updateFocusCache(nil)
        TestApp.shared.isAppHidden = true
        let ignored = handleNativePopupHide(
            pid: TestApp.shared.pid,
            focusedWorkspace: storedFocusedWorkspace(forPid: TestApp.shared.pid),
            wasAlreadyHiddenByAeroSpace: true,
            now: t0 + .milliseconds(100),
        )
        assertNil(ignored)
        updateFocusCache(normalOnA, now: t0 + .milliseconds(120))
        assertEquals(globalFocus.workspace, workspaceA)
        assertEquals(globalFocus.windowOrNil, normalOnA)
    }

    @Test func testPinningPopupKeepsItOpenAcrossAppsAndWorkspacesAndSyncsSiblings() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        _ = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .other)
        _ = TestWindow.new(id: 2, parent: workspaceB.rootTilingContainer, app: .other)
        let edge1 = TestWindow.new(id: 3, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let edge2 = TestWindow.new(id: 4, parent: workspaceA.floatingWindowsContainer, app: .shared)
        _ = edge1.focusWindow()
        #expect(!TestApp.shared.isPopupKeptOpen)

        // Pin via `sticky` toggle: pins both siblings and keeps app open
        _ = await parseCommand("sticky").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(edge1.isSticky)
        #expect(edge2.isSticky)
        #expect(TestApp.shared.isPopupKeptOpen)
        #expect(TestApp.shared.hasPinnedPopupWindow)

        // Switching to another workspace moves pinned pop-ups along and never hides them
        _ = workspaceB.focusWorkspace()
        moveStickyWindowsToVisibleWorkspaces()
        assertEquals(edge1.nodeWorkspace, workspaceB)
        assertEquals(edge2.nodeWorkspace, workspaceB)
        assertEquals(
            actionForWindowOnInvisibleWorkspace(
                isInHiddenAppsContainer: false,
                isAppHidden: false,
                isScratchpad: true,
                isFocusedApp: false,
                isPopupKeptOpen: TestApp.shared.isPopupKeptOpen,
                isSticky: edge1.isSticky,
            ),
            .skip,
        )

        // Clicking / focusing the pinned pop-up preserves `isSticky` instead of calling summonScratchpadWindow
        onNativeFocusChangedForScratchpads(from: nil, to: edge1)
        #expect(edge1.isSticky)
        #expect(edge2.isSticky)

        // Unpin via `sticky` toggle: clears both siblings and returns to normal pop-up behavior
        _ = edge1.focusWindow()
        _ = await parseCommand("sticky").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(!edge1.isSticky)
        #expect(!edge2.isSticky)
        #expect(!TestApp.shared.isPopupKeptOpen)
    }

    @Test func testTilingPopupKeepsItOpenOnVisibleWorkspaceAndTransitionsCleanlyWithPin() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        _ = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .other)
        _ = TestWindow.new(id: 2, parent: workspaceB.rootTilingContainer, app: .other)
        let edge1 = TestWindow.new(id: 3, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let edge2 = TestWindow.new(id: 4, parent: workspaceA.floatingWindowsContainer, app: .shared)
        _ = edge1.focusWindow()

        // Tile pop-up: kept open while workspace A is visible, and clicking it does not float it back
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(edge1.parent is TilingContainer)
        #expect(TestApp.shared.isPopupKeptOpen)
        onNativeFocusChangedForScratchpads(from: nil, to: edge1)
        #expect(edge1.parent is TilingContainer)

        // Switching to workspace B makes workspace A invisible: no longer kept open right now, so workspace hide hides it
        _ = workspaceB.focusWorkspace()
        #expect(!TestApp.shared.isPopupKeptOpen)
        #expect(TestApp.shared.isPopupKeptOpenOnAnyWorkspace)
        assertEquals(
            actionForWindowOnInvisibleWorkspace(
                isInHiddenAppsContainer: false,
                isAppHidden: false,
                isScratchpad: true,
                isFocusedApp: false,
                isPopupKeptOpen: TestApp.shared.isPopupKeptOpen,
            ),
            .hidePopupApp,
        )

        // Back to workspace A: transition Tiled -> Pinned floats & pins both siblings
        _ = edge1.focusWindow()
        _ = await parseCommand("sticky").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(edge1.isFloating && edge1.isSticky)
        #expect(edge2.isFloating && edge2.isSticky)

        // Transition Pinned -> Tiled unpins siblings too
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(edge1.parent is TilingContainer && !edge1.isSticky)
        #expect(!edge2.isSticky)

        // Transition Tiled -> Floating returns to normal pop-up
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(edge1.isFloating)
        #expect(!TestApp.shared.isPopupKeptOpen)
        #expect(!TestApp.shared.isPopupKeptOpenOnAnyWorkspace)
    }

    @Test func testTiledPopupHiddenForInvisibleWorkspaceRemainsWorkspaceMemberUntilExplicitCmdH() {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        _ = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .other)
        let edge = TestWindow.new(id: 2, parent: workspaceB.rootTilingContainer, app: .shared)
        _ = workspaceA.focusWorkspace()

        // Hidden only because workspace B is invisible: still a member of workspace B for user & focus restoration
        TestApp.shared.isAppHidden = true
        markTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid)
        #expect(edge.isTiledPopupHiddenForInvisibleWorkspace)
        #expect(edge.isKeptOpenPopup)
        #expect(!edge.isHiddenPopup)
        assertEquals(workspaceB.windowsForUser, [edge])
        #expect(!workspaceB.isEmptyForUser)
        assertEquals(workspaceB.toLiveFocus().windowOrNil, edge)

        // Also works when automatically-unhide-macos-hidden-apps = false moved it to MacosHiddenAppsWindowsContainer
        enterMacOsNativeUnconventionalState(
            window: edge,
            container: workspaceB.macOsNativeHiddenAppsWindowsContainer,
            adaptiveWeight: WEIGHT_DOESNT_MATTER,
        )
        #expect(edge.isTiledPopupHiddenForInvisibleWorkspace)
        #expect(edge.isKeptOpenPopup)
        #expect(!edge.isHiddenPopup)
        assertEquals(workspaceB.toLiveFocus().windowOrNil, edge)

        // Explicit Cmd-H clears invisible-workspace flag and unpins so it is skipped as a hidden pop-up
        edge.isSticky = true
        _ = handleNativePopupHide(pid: TestApp.shared.pid, focusedWorkspace: nil, wasAlreadyHiddenByAeroSpace: false)
        #expect(!edge.isSticky)
        #expect(!edge.isTiledPopupHiddenForInvisibleWorkspace)
        #expect(!edge.isKeptOpenPopup)
        #expect(edge.isHiddenPopup)
    }

    @Test func testReturnKeptOpenPopupToPopupModeHandlesPinnedTiledAndHiddenTiled() {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let other = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .other)
        let edge = TestWindow.new(id: 2, parent: workspaceA.rootTilingContainer, app: .shared)
        _ = edge.focusWindow()

        // Tiled -> return to pop-up floats it back
        #expect(edge.isKeptOpenPopup)
        returnKeptOpenPopupToPopupMode(pid: TestApp.shared.pid)
        #expect(edge.isFloating)
        #expect(!edge.isKeptOpenPopup)

        // Pinned -> return to pop-up unpins it
        edge.isSticky = true
        #expect(edge.isKeptOpenPopup)
        returnKeptOpenPopupToPopupMode(pid: TestApp.shared.pid)
        #expect(!edge.isSticky)
        #expect(!edge.isKeptOpenPopup)

        // Hidden-for-invisible-workspace in MacosHiddenAppsWindowsContainer -> resets layoutReason to floating
        _ = other.focusWindow()
        edge.bind(to: workspaceB.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        TestApp.shared.isAppHidden = true
        markTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid)
        enterMacOsNativeUnconventionalState(
            window: edge,
            container: workspaceB.macOsNativeHiddenAppsWindowsContainer,
            adaptiveWeight: WEIGHT_DOESNT_MATTER,
        )
        #expect(edge.isTiledPopupHiddenForInvisibleWorkspace)
        returnKeptOpenPopupToPopupMode(pid: TestApp.shared.pid)
        #expect(!edge.isTiledPopupHiddenForInvisibleWorkspace)
        assertEquals(edge.layoutReason, .macos(prevParentKind: .floatingWindowsContainer))
        #expect(edge.isHiddenPopup)
    }

    @Test func testDismissingAnotherPopupReturnsFocusToKeptOpenPopupOverUnrelatedFloatingWindow() {
        let edgePad = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let whatsappPad = Scratchpad(appId: TestApp.other.rawAppBundleId!, widthPercent: 60, heightPercent: 60)
        config.scratchpads["edge"] = edgePad
        config.scratchpads["whatsapp"] = whatsappPad
        let workspace = Workspace.get(byName: "a")
        _ = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, app: .other)
        let edge = TestWindow.new(id: 2, parent: workspace.rootTilingContainer, app: .shared)
        let whatsapp = TestWindow.new(id: 3, parent: Workspace.get(byName: "b").floatingWindowsContainer, app: .other)

        // Focus tiled Edge, summon WhatsApp over it, then dismiss WhatsApp: focus must return to Edge
        _ = edge.focusWindow()
        summonScratchpadWindow(whatsapp, whatsappPad, to: workspace)
        _ = whatsapp.focusWindow()
        TestApp.other.isAppHidden = true
        let next = updateFocusAfterDismissingPopup(workspace: workspace, dismissedPid: TestApp.other.pid, wasActive: true)
        assertEquals(next.windowOrNil, edge)
        assertEquals(globalFocus.windowOrNil, edge)
    }

    @Test func testNewlyDetectedPopupInInitialTilingParentIsNotMistakenForTiledSibling() async {
        let pad = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        config.scratchpads["edge"] = pad
        let workspace = Workspace.get(byName: "a")
        _ = workspace.focusWorkspace()

        // Conventional windows start bound to rootTilingContainer before runOnWindowDetected runs:
        // detection must float it as a normal pop-up, not mistake it for an already-tiled sibling
        let firstWindow = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .shared)
        await runOnWindowDetected(ifConventional: firstWindow)
        #expect(firstWindow.isFloating)
        #expect(!firstWindow.isSticky)
        #expect(!TestApp.shared.isPopupKeptOpen)

        // When an actual tiled sibling exists, a newly detected second window floats without un-tiling the first
        _ = firstWindow.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(firstWindow.parent is TilingContainer)
        #expect(isTemporarilyTiledPopup(firstWindow.windowId))
        let secondWindow = TestWindow.new(id: 2, parent: workspace.rootTilingContainer, app: .shared)
        await runOnWindowDetected(ifConventional: secondWindow)
        #expect(firstWindow.parent is TilingContainer)
        #expect(secondWindow.isFloating)
        assertEquals(secondWindow.nodeWorkspace, workspace)

        // When a pinned sibling exists, a newly detected window floats and inherits isSticky
        _ = firstWindow.focusWindow()
        _ = await parseCommand("sticky").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(firstWindow.isSticky && secondWindow.isSticky)
        let thirdWindow = TestWindow.new(id: 3, parent: workspace.rootTilingContainer, app: .shared)
        await runOnWindowDetected(ifConventional: thirdWindow)
        #expect(thirdWindow.isFloating && thirdWindow.isSticky)
    }

    @Test func testPinnedPopupFocusCheckAndReturnToPopupRespectNativeFrontmostApp() {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let edge = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, app: .shared)
        edge.isSticky = true
        _ = edge.focusWindow()

        // When Edge is frontmost, it is effectively focused; when a windowless app (e.g. Finder/Desktop) is frontmost,
        // globalFocus still holds Edge, but isPopupAppEffectivelyFocused must return false so the shortcut activates Edge
        #expect(isPopupAppEffectivelyFocused(pid: TestApp.shared.pid, app: TestApp.shared, frontmostPid: TestApp.shared.pid))
        #expect(!isPopupAppEffectivelyFocused(pid: TestApp.shared.pid, app: TestApp.shared, frontmostPid: 99999))
    }

    @Test func testAutomaticHideOfTiledPopupOnInvisibleWorkspacePreservesRestoreMarker() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        _ = TestWindow.new(id: 1, parent: workspaceB.rootTilingContainer, app: .other)
        let edge = TestWindow.new(id: 2, parent: workspaceA.floatingWindowsContainer, app: .shared)
        _ = edge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)

        // While workspace A is visible, automatic hide does not apply
        #expect(!shouldPreserveTiledPopupAcrossAutomaticHide(of: TestApp.shared))

        // After switching to B (even before layoutWorkspaces runs), workspace A is invisible so ANY automatic hide path
        // (such as hidePopups from summoning another scratchpad on B) preserves the invisible-workspace restore marker
        _ = workspaceB.focusWorkspace()
        #expect(shouldPreserveTiledPopupAcrossAutomaticHide(of: TestApp.shared))
    }

    @Test func testHiddenTiledPopupPreservesWorkspaceMruForBothEditorAndPopupFocused() async throws {
        config.automaticallyUnhideMacosHiddenApps = false
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let editor = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .other)
        let edge = TestWindow.new(id: 2, parent: workspaceA.rootTilingContainer, app: .shared)
        _ = TestWindow.new(id: 3, parent: workspaceB.rootTilingContainer, app: .other)

        // Case 1: Editor was last focused on workspace A before switching to B and hiding Edge
        _ = editor.focusWindow()
        _ = workspaceB.focusWorkspace()
        TestApp.shared.isAppHidden = true
        markTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid)
        enterMacOsNativeUnconventionalState(
            window: edge,
            container: workspaceA.macOsNativeHiddenAppsWindowsContainer,
            adaptiveWeight: WEIGHT_DOESNT_MATTER,
        )
        assertEquals(workspaceA.toLiveFocus().windowOrNil, editor)
        try await exitMacOsNativeUnconventionalState(window: edge, prevParentKind: .tilingContainer, workspace: workspaceA, .nonCancellable)
        assertEquals(workspaceA.toLiveFocus().windowOrNil, editor)

        // Case 2: Edge was last focused on workspace A before switching to B and hiding Edge
        TestApp.shared.isAppHidden = false
        clearTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid)
        _ = edge.focusWindow()
        _ = workspaceB.focusWorkspace()
        TestApp.shared.isAppHidden = true
        markTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid)
        enterMacOsNativeUnconventionalState(
            window: edge,
            container: workspaceA.macOsNativeHiddenAppsWindowsContainer,
            adaptiveWeight: WEIGHT_DOESNT_MATTER,
        )
        assertEquals(workspaceA.toLiveFocus().windowOrNil, edge)
        try await exitMacOsNativeUnconventionalState(window: edge, prevParentKind: .tilingContainer, workspace: workspaceA, .nonCancellable)
        assertEquals(workspaceA.toLiveFocus().windowOrNil, edge)
    }

    @Test func testCmdHOnTiledPopupResetsTilingAndRestoresPreTilingFrameOnReactivation() async {
        let pad = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        config.scratchpads["edge"] = pad
        let workspaceA = Workspace.get(byName: "a")
        _ = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .other)
        let savedRect = Rect(topLeftX: 120, topLeftY: 90, width: 640, height: 480)
        let edge = TestWindow.new(id: 2, parent: workspaceA.floatingWindowsContainer, rect: savedRect, app: .shared)
        edge.lastObservedFloatingRect = savedRect
        _ = edge.focusWindow()

        // Tile Edge, then explicitly hide via Cmd-H
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(edge.parent is TilingContainer)
        #expect(isTemporarilyTiledPopup(edge.windowId))

        TestApp.shared.isAppHidden = true
        _ = handleNativePopupHide(
            pid: TestApp.shared.pid,
            focusedWorkspace: workspaceA,
            wasAlreadyHiddenByAeroSpace: false,
        )
        #expect(edge.isFloating)
        #expect(!isTemporarilyTiledPopup(edge.windowId))
        #expect(edge.isHiddenPopup)

        // Switch to workspace B and reactivate Edge (e.g. from Dock): must summon floating on B at its saved pre-tiling frame
        let workspaceB = Workspace.get(byName: "b")
        _ = workspaceB.focusWorkspace()
        TestApp.shared.isAppHidden = false
        onNativeFocusChangedForScratchpads(from: nil, to: edge)
        #expect(edge.isFloating)
        assertEquals(edge.nodeWorkspace, workspaceB)
        let restoredRect = try? await edge.getAxRect(.nonCancellable)
        assertEquals(restoredRect?.topLeftCorner, savedRect.topLeftCorner)
        assertEquals(restoredRect?.size, savedRect.size)
    }

    @Test func testDraggingPinnedMultiWindowPopupAcrossMonitorsPreservesSiblingSticky() {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let workspaceC = Workspace.get(byName: "c")
        let edge1 = TestWindow.new(id: 1, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let edge2 = TestWindow.new(id: 2, parent: workspaceA.floatingWindowsContainer, app: .shared)
        edge1.isSticky = true
        edge2.isSticky = true
        _ = edge1.focusWindow()

        // Dragging pinned edge1 to another monitor's workspace B keeps edge2 pinned too
        moveFloatingWindow(edge1, to: workspaceB)
        assertEquals(edge1.nodeWorkspace, workspaceB)
        assertEquals(edge2.nodeWorkspace, workspaceB)
        #expect(edge1.isSticky)
        #expect(edge2.isSticky)

        // Switching workspaces moves BOTH pinned siblings together
        _ = workspaceC.focusWorkspace()
        moveStickyWindowsToVisibleWorkspaces()
        assertEquals(edge1.nodeWorkspace, workspaceC)
        assertEquals(edge2.nodeWorkspace, workspaceC)
    }

    @Test func testResizeScratchpadWindowInPlacePreservesPinAndTileState() async {
        let initialPad = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let resizedPad = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 50, heightPercent: 60)
        config.scratchpads["edge"] = initialPad
        let workspace = Workspace.get(byName: "a")
        let startRect = Rect(topLeftX: 100, topLeftY: 100, width: 700, height: 500)
        let edge = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: startRect, app: .shared)
        edge.lastObservedFloatingRect = startRect
        edge.isSticky = true
        _ = edge.focusWindow()

        // Adjusting size slider while pinned resizes in place without clearing isSticky
        config.scratchpads["edge"] = resizedPad
        resizeScratchpadWindowInPlace(edge, to: resizedPad, in: workspace)
        #expect(edge.isSticky)
        #expect(edge.isFloating)
        let pinnedRect = try? await edge.getAxRect(.nonCancellable)
        let expectedSize = scratchpadFrame(resizedPad, monitorVisibleRect: workspace.workspaceMonitorInfo.visibleRect).size
        assertEquals(pinnedRect?.size, expectedSize)

        // Adjusting size slider while tiled keeps it tiled and updates the frame restored on float-back
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(edge.parent is TilingContainer)
        let newerPad = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 40, heightPercent: 50)
        config.scratchpads["edge"] = newerPad
        resizeScratchpadWindowInPlace(edge, to: newerPad, in: workspace)
        #expect(edge.parent is TilingContainer)

        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(edge.isFloating)
        let restoredAfterFloat = try? await edge.getAxRect(.nonCancellable)
        let expectedNewSize = scratchpadFrame(newerPad, monitorVisibleRect: workspace.workspaceMonitorInfo.visibleRect).size
        assertEquals(restoredAfterFloat?.size, expectedNewSize)
    }

    @Test func testReturnToPopupOnHiddenTiledWindowRestoresPreTilingFrameOnNextSummon() async {
        config.automaticallyUnhideMacosHiddenApps = false
        let pad = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        config.scratchpads["edge"] = pad
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let other = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .other)
        let savedRect = Rect(topLeftX: 150, topLeftY: 110, width: 580, height: 420)
        let edge = TestWindow.new(id: 2, parent: workspaceB.floatingWindowsContainer, rect: savedRect, app: .shared)
        edge.lastObservedFloatingRect = savedRect
        _ = edge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(edge.parent is TilingContainer)

        // Switch away so Edge hides into MacosHiddenAppsWindowsContainer, then click "Return to Pop-up"
        _ = other.focusWindow()
        TestApp.shared.isAppHidden = true
        markTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid)
        enterMacOsNativeUnconventionalState(
            window: edge,
            container: workspaceB.macOsNativeHiddenAppsWindowsContainer,
            adaptiveWeight: WEIGHT_DOESNT_MATTER,
        )
        returnKeptOpenPopupToPopupMode(pid: TestApp.shared.pid, frontmostPid: TestApp.other.pid)
        assertEquals(edge.layoutReason, .macos(prevParentKind: .floatingWindowsContainer))

        // Summoning Edge later restores the exact saved pre-tiling frame instead of falling back to configured defaults
        TestApp.shared.isAppHidden = false
        summonScratchpadWindow(edge, pad, to: workspaceA)
        let restoredRect = try? await edge.getAxRect(.nonCancellable)
        assertEquals(restoredRect?.topLeftCorner, savedRect.topLeftCorner)
        assertEquals(restoredRect?.size, savedRect.size)
    }

    @Test func testResizeFloatingSiblingOfTiledPopupDoesNotUntileSibling() async {
        let initialPad = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let resizedPad = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 50, heightPercent: 55)
        config.scratchpads["edge"] = initialPad
        let workspace = Workspace.get(byName: "a")
        let tiledEdge = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, app: .shared)
        let floatingSibling = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, rect: Rect(topLeftX: 80, topLeftY: 80, width: 600, height: 400), app: .shared)
        floatingSibling.lastObservedFloatingRect = Rect(topLeftX: 80, topLeftY: 80, width: 600, height: 400)
        _ = tiledEdge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(tiledEdge.parent is TilingContainer)

        // Resizing the floating sibling via Window Panel must NOT un-tile tiledEdge
        config.scratchpads["edge"] = resizedPad
        resizeScratchpadWindowInPlace(floatingSibling, to: resizedPad, in: workspace)
        #expect(tiledEdge.parent is TilingContainer)
        #expect(floatingSibling.isFloating)
        #expect(TestApp.shared.isPopupKeptOpen)
        let expectedSize = scratchpadFrame(resizedPad, monitorVisibleRect: workspace.workspaceMonitorInfo.visibleRect).size
        assertEquals(try? await floatingSibling.getAxRect(.nonCancellable)?.size, expectedSize)
    }

    @Test func testCmdHOnTiledPopupRestoresPreTilingFrameOnSameWorkspaceReactivation() async {
        let pad = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        config.scratchpads["edge"] = pad
        let workspace = Workspace.get(byName: "a")
        _ = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)
        let savedRect = Rect(topLeftX: 140, topLeftY: 95, width: 620, height: 460)
        let edge = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, rect: savedRect, app: .shared)
        edge.lastObservedFloatingRect = savedRect
        // Summon once so popupConfigSizes records the window, then move back to savedRect and tile
        summonScratchpadWindow(edge, pad, to: workspace)
        edge.setAxFrame(savedRect.topLeftCorner, savedRect.size)
        edge.lastObservedFloatingRect = savedRect
        _ = edge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(edge.parent is TilingContainer)
        // Simulate tile-sized native frame while tiled
        edge.setAxFrame(Point(x: 0, y: 0), CGSize(width: 900, height: 900))

        // Cmd-H on the same workspace, then reactivate from Dock WITHOUT switching workspaces
        TestApp.shared.isAppHidden = true
        _ = handleNativePopupHide(pid: TestApp.shared.pid, focusedWorkspace: workspace, wasAlreadyHiddenByAeroSpace: false)
        #expect(edge.isFloating)
        #expect(hasPreTilingPopupFrame(edge.windowId))

        TestApp.shared.isAppHidden = false
        onNativeFocusChangedForScratchpads(from: nil, to: edge)
        #expect(edge.isFloating)
        assertEquals(edge.nodeWorkspace, workspace)
        #expect(!hasPreTilingPopupFrame(edge.windowId))
        let restoredRect = try? await edge.getAxRect(.nonCancellable)
        assertEquals(restoredRect?.topLeftCorner, savedRect.topLeftCorner)
        assertEquals(restoredRect?.size, savedRect.size)
    }

    @Test func testConfigReloadFloatsNewlyConfiguredTileBeforeComputingKeepOpenExemptions() async {
        let workspace = Workspace.get(byName: "a")
        let editor = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)
        let edge = TestWindow.new(id: 2, parent: workspace.rootTilingContainer, app: .shared)
        _ = editor.focusWindow()

        // Newly add Edge to scratchpads while it is an ordinary tiled window (not intentionally temporarily tiled)
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        floatNewlyConfiguredScratchpadTiles([editor, edge])
        #expect(edge.isFloating)
        #expect(!keptOpenPopupPidsRightNow().contains(TestApp.shared.pid))

        // Conversely, an intentionally temporarily tiled pop-up stays tiled and kept open across reload
        _ = edge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(isTemporarilyTiledPopup(edge.windowId))
        floatNewlyConfiguredScratchpadTiles([editor, edge], previousScratchpadAppIds: [TestApp.shared.rawAppBundleId!])
        #expect(edge.parent is TilingContainer)
        #expect(keptOpenPopupPidsRightNow().contains(TestApp.shared.pid))
    }

    @Test func testFocusingHiddenFloatingSiblingOfTiledPopupByIdPreservesTileOnOriginalWorkspace() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let tiledEdge = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .shared)
        let floatingSibling = TestWindow.new(id: 2, parent: workspaceA.floatingWindowsContainer, app: .shared)
        _ = TestWindow.new(id: 3, parent: workspaceB.rootTilingContainer, app: .other)
        _ = workspaceB.focusWorkspace()

        // Hide Edge for invisible workspace A, then run `focus --window-id` for the floating sibling
        TestApp.shared.isAppHidden = true
        markTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid)
        let result = await parseCommand("focus --window-id \(floatingSibling.windowId)").cmdOrDie.run(.defaultEnv, .emptyStdin)
        // Must succeed, unhide, switch to workspace A focusing the floating sibling, and keep tiledEdge tiled on A
        assertEquals(result.exitCode.rawValue, 0)
        #expect(!TestApp.shared.isAppHidden)
        #expect(!isTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid))
        assertEquals(globalFocus.workspace, workspaceA)
        assertEquals(globalFocus.windowOrNil, floatingSibling)
        #expect(tiledEdge.parent is TilingContainer)
        assertEquals(tiledEdge.nodeWorkspace, workspaceA)
        assertEquals(floatingSibling.nodeWorkspace, workspaceA)
    }

    @Test func testReturnToPopupClearsStickyOnMinimizedSiblingWithoutUnminimizing() {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let visibleEdge = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, app: .shared)
        let minimizedEdge = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        visibleEdge.isSticky = true
        minimizedEdge.isSticky = true
        enterMacOsNativeUnconventionalState(window: minimizedEdge, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        _ = visibleEdge.focusWindow()

        returnKeptOpenPopupToPopupMode(pid: TestApp.shared.pid)
        #expect(!visibleEdge.isSticky)
        #expect(!minimizedEdge.isSticky)
        #expect(minimizedEdge.parent is MacosMinimizedWindowsContainer)
    }

    @Test func testPinningFromFloatingSiblingRestoresPreTilingFrameOfTiledSibling() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let savedRect = Rect(topLeftX: 110, topLeftY: 85, width: 610, height: 450)
        let tiledEdge = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: savedRect, app: .shared)
        tiledEdge.lastObservedFloatingRect = savedRect
        let floatingSibling = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        _ = tiledEdge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(tiledEdge.parent is TilingContainer)
        tiledEdge.setAxFrame(Point(x: 0, y: 0), CGSize(width: 900, height: 900))

        // Pin from the floating sibling: tiledEdge must float, become sticky, AND restore its saved pre-tiling frame
        _ = floatingSibling.focusWindow()
        _ = await parseCommand("sticky").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(floatingSibling.isSticky)
        #expect(tiledEdge.isFloating && tiledEdge.isSticky)
        let restoredRect = try? await tiledEdge.getAxRect(.nonCancellable)
        assertEquals(restoredRect?.topLeftCorner, savedRect.topLeftCorner)
        assertEquals(restoredRect?.size, savedRect.size)
    }

    @Test func testMovingFloatingSiblingToAnotherWorkspaceOrMonitorPreservesTiledSibling() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        _ = TestWindow.new(id: 1, parent: workspaceB.rootTilingContainer, app: .other)
        _ = TestWindow.new(id: 4, parent: workspaceA.rootTilingContainer, app: .other)
        let tiledEdge = TestWindow.new(id: 2, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let floatingSibling = TestWindow.new(id: 3, parent: workspaceA.floatingWindowsContainer, app: .shared)
        _ = tiledEdge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(tiledEdge.parent is TilingContainer)

        // Sending floatingSibling to workspace B via command preserves tiledEdge as a tile on B
        _ = floatingSibling.focusWindow()
        _ = await parseCommand("move-node-to-workspace --focus-follows-window b").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(floatingSibling.nodeWorkspace, workspaceB)
        #expect(floatingSibling.isFloating)
        assertEquals(tiledEdge.nodeWorkspace, workspaceB)
        #expect(tiledEdge.parent is TilingContainer)
        #expect(TestApp.shared.isPopupKeptOpen)

        // Dragging floatingSibling back to workspace A via mouse also preserves tiledEdge as a tile on A
        moveFloatingWindow(floatingSibling, to: workspaceA)
        assertEquals(floatingSibling.nodeWorkspace, workspaceA)
        assertEquals(tiledEdge.nodeWorkspace, workspaceA)
        #expect(tiledEdge.parent is TilingContainer)
    }

    @Test func testCmdHReactivatedViaFloatingSiblingRestoresFormerTiledSiblingFrame() async {
        let pad = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        config.scratchpads["edge"] = pad
        let workspace = Workspace.get(byName: "a")
        _ = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)
        let savedRect = Rect(topLeftX: 130, topLeftY: 90, width: 630, height: 470)
        let windowA = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, rect: savedRect, app: .shared)
        windowA.lastObservedFloatingRect = savedRect
        let windowB = TestWindow.new(id: 3, parent: workspace.floatingWindowsContainer, rect: Rect(topLeftX: 200, topLeftY: 120, width: 500, height: 400), app: .shared)
        // Summon once so popupConfigSizes records both windows
        summonScratchpadWindow(windowB, pad, to: workspace)
        windowA.setAxFrame(savedRect.topLeftCorner, savedRect.size)
        windowA.lastObservedFloatingRect = savedRect

        // Tile windowA, focus floating sibling windowB, then press Cmd-H
        _ = windowA.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(windowA.parent is TilingContainer)
        windowA.setAxFrame(Point(x: 0, y: 0), CGSize(width: 900, height: 900))

        _ = windowB.focusWindow()
        TestApp.shared.isAppHidden = true
        _ = handleNativePopupHide(pid: TestApp.shared.pid, focusedWorkspace: workspace, wasAlreadyHiddenByAeroSpace: false)
        #expect(windowA.isFloating)
        #expect(hasPreTilingPopupFrame(windowA.windowId))

        // Reactivating windowB on the SAME workspace must restore windowA's saved pre-tiling frame while keeping windowB MRU
        TestApp.shared.isAppHidden = false
        onNativeFocusChangedForScratchpads(from: nil, to: windowB)
        #expect(!hasPreTilingPopupFrame(windowA.windowId))
        let restoredA = try? await windowA.getAxRect(.nonCancellable)
        assertEquals(restoredA?.topLeftCorner, savedRect.topLeftCorner)
        assertEquals(restoredA?.size, savedRect.size)
        assertEquals(workspace.floatingWindowsContainer.mostRecentChild, windowB)
    }

    @Test func testConfigReloadNormalizesHiddenOrdinaryTileReturnLayoutWithoutUnhiding() async throws {
        config.automaticallyUnhideMacosHiddenApps = false
        let workspace = Workspace.get(byName: "a")
        let editor = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)
        let hiddenTile = TestWindow.new(id: 2, parent: workspace.rootTilingContainer, app: .shared)
        _ = editor.focusWindow()

        // Cmd-H an ordinary tiled app BEFORE configuring it as a scratchpad
        TestApp.shared.isAppHidden = true
        enterMacOsNativeUnconventionalState(
            window: hiddenTile,
            container: workspace.macOsNativeHiddenAppsWindowsContainer,
            adaptiveWeight: WEIGHT_DOESNT_MATTER,
        )
        assertEquals(hiddenTile.layoutReason, .macos(prevParentKind: .tilingContainer))

        // Add app to scratchpads and reload: saved return layout must normalize to floating without unhiding
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        floatNewlyConfiguredScratchpadTiles([editor, hiddenTile])
        #expect(TestApp.shared.isAppHidden)
        assertEquals(hiddenTile.layoutReason, .macos(prevParentKind: .floatingWindowsContainer))
        #expect(hiddenTile.prevTilingSlot == nil)

        // When later activated from Dock, exiting hidden container floats it instead of re-tiling it
        TestApp.shared.isAppHidden = false
        if case .macos(let prevKind) = hiddenTile.layoutReason {
            try await exitMacOsNativeUnconventionalState(window: hiddenTile, prevParentKind: prevKind, workspace: workspace, .nonCancellable)
        }
        #expect(hiddenTile.isFloating)
        #expect(!TestApp.shared.isPopupKeptOpen)
    }

    @Test func testReturnToPopupAndTileTransitionResetMinimizedSiblingLayoutsAndSticky() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let mainEdge = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, app: .shared)
        let minimizedTile = TestWindow.new(id: 2, parent: workspace.rootTilingContainer, app: .shared)
        _ = mainEdge.focusWindow()
        markTemporarilyTiledPopup(minimizedTile.windowId)
        enterMacOsNativeUnconventionalState(window: minimizedTile, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        assertEquals(minimizedTile.layoutReason, .macos(prevParentKind: .tilingContainer))

        // Return to Pop-up clears minimized former tile's saved tiling return layout without unminimizing
        _ = mainEdge.focusWindow()
        returnKeptOpenPopupToPopupMode(pid: TestApp.shared.pid)
        assertEquals(minimizedTile.layoutReason, .macos(prevParentKind: .floatingWindowsContainer))
        #expect(minimizedTile.prevTilingSlot == nil)
        #expect(minimizedTile.parent is MacosMinimizedWindowsContainer)

        // Transitioning from Pin to Tile also clears isSticky on a minimized pinned sibling
        mainEdge.isSticky = true
        minimizedTile.isSticky = true
        _ = mainEdge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(mainEdge.parent is TilingContainer)
        #expect(!minimizedTile.isSticky)
    }

    @Test func testTilingSiblingPreservesMinimizedTiledSiblingIntentAcrossReload() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let windowA = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, app: .shared)
        let windowB = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        _ = windowA.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(isTemporarilyTiledPopup(windowA.windowId))
        enterMacOsNativeUnconventionalState(window: windowA, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        assertEquals(windowA.layoutReason, .macos(prevParentKind: .tilingContainer))

        // Tiling floating sibling B must NOT strip minimized A's intentional tile marker
        _ = windowB.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(isTemporarilyTiledPopup(windowA.windowId))
        floatNewlyConfiguredScratchpadTiles([windowA, windowB], previousScratchpadAppIds: [TestApp.shared.rawAppBundleId!])
        assertEquals(windowA.layoutReason, .macos(prevParentKind: .tilingContainer))
    }

    @Test func testNativeFullscreenPopupsNeverBecomeUnintentionalKeptOpenTiles() async throws {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        _ = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)

        // Case 1: Floating pop-up entering native fullscreen records .floatingWindowsContainer and exits floating
        let edge = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        enterMacOsNativeUnconventionalState(window: edge, container: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)
        assertEquals(edge.layoutReason, .macos(prevParentKind: .floatingWindowsContainer))
        if case .macos(let prevKind) = edge.layoutReason {
            try await exitMacOsNativeUnconventionalState(window: edge, prevParentKind: prevKind, workspace: workspace, .nonCancellable)
        }
        #expect(edge.isFloating)
        #expect(!TestApp.shared.isPopupKeptOpen)

        // Case 2: Post-normalization `.macos(prevParentKind: .macosFullscreenWindowsContainer)` is normalized to floating
        // on config reload and never tiles an unmarked pop-up on exit
        edge.bind(to: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1, index: INDEX_BIND_LAST)
        edge.layoutReason = .macos(prevParentKind: .macosFullscreenWindowsContainer)
        floatNewlyConfiguredScratchpadTiles([edge], previousScratchpadAppIds: [TestApp.shared.rawAppBundleId!])
        assertEquals(edge.layoutReason, .macos(prevParentKind: .floatingWindowsContainer))

        // Direct exit with `.macosFullscreenWindowsContainer` on an unmarked pop-up also floats instead of tiling
        edge.layoutReason = .macos(prevParentKind: .macosFullscreenWindowsContainer)
        try await exitMacOsNativeUnconventionalState(
            window: edge,
            prevParentKind: .macosFullscreenWindowsContainer,
            workspace: workspace,
            .nonCancellable,
        )
        #expect(edge.isFloating)
        #expect(!TestApp.shared.isPopupKeptOpen)
    }

    @Test func testReturningFloatingOrPinningTiledPopupAfterFillScreenPreservesFrameAcrossLayout() async throws {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        _ = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)
        let savedRect = Rect(topLeftX: 120, topLeftY: 100, width: 640, height: 480)
        let edge = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, rect: savedRect, app: .shared)
        edge.lastObservedFloatingRect = savedRect

        // Path 1: Tile -> Fill screen -> Return to Pop-up -> layoutWorkspace()
        _ = edge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        _ = await parseCommand("fullscreen on").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(edge.isFullscreen)
        returnKeptOpenPopupToPopupMode(pid: TestApp.shared.pid)
        #expect(!edge.isFullscreen)
        try await workspace.layoutWorkspace()
        var rectAfterLayout = try #require(try await edge.getAxRect(.nonCancellable))
        assertEquals(rectAfterLayout.topLeftCorner, savedRect.topLeftCorner)
        assertEquals(rectAfterLayout.size, savedRect.size)

        // Path 2: Tile -> Fill screen -> layout floating -> layoutWorkspace()
        edge.lastObservedFloatingRect = savedRect
        _ = edge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        _ = await parseCommand("fullscreen on").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(edge.isFullscreen)
        _ = await parseCommand("layout floating").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(!edge.isFullscreen)
        try await workspace.layoutWorkspace()
        rectAfterLayout = try #require(try await edge.getAxRect(.nonCancellable))
        assertEquals(rectAfterLayout.topLeftCorner, savedRect.topLeftCorner)
        assertEquals(rectAfterLayout.size, savedRect.size)

        // Path 3: Tile -> Fill screen -> Pin (sticky) -> layoutWorkspace()
        edge.lastObservedFloatingRect = savedRect
        _ = edge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        _ = await parseCommand("fullscreen on").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(edge.isFullscreen)
        _ = await parseCommand("sticky on").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(!edge.isFullscreen)
        #expect(edge.isSticky)
        try await workspace.layoutWorkspace()
        rectAfterLayout = try #require(try await edge.getAxRect(.nonCancellable))
        assertEquals(rectAfterLayout.topLeftCorner, savedRect.topLeftCorner)
        assertEquals(rectAfterLayout.size, savedRect.size)
    }

    @Test func testConfigReloadClearsInheritedPinAndFloatsInvisibleTileOfNewlyConfiguredPopup() {
        let workspace = Workspace.get(byName: "a")
        let editor = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)
        let pinnedOrdinary = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        pinnedOrdinary.isSticky = true
        let invisibleTile = TestWindow.new(id: 3, parent: workspace.rootTilingContainer, app: .shared)
        invisibleTile.lifeStatus = .invisible
        _ = editor.focusWindow()

        // Newly add the app to [scratchpad] (it was NOT in previousScratchpadAppIds):
        // inherited ordinary pin is cleared and the invisible tile on another Space is floated too
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        floatNewlyConfiguredScratchpadTiles([editor, pinnedOrdinary, invisibleTile], previousScratchpadAppIds: [])
        #expect(!pinnedOrdinary.isSticky)
        #expect(invisibleTile.isFloating)
        #expect(!keptOpenPopupPidsRightNow().contains(TestApp.shared.pid))

        // When the invisible window becomes alive again, it is floating and does not exempt the app from auto-hide
        invisibleTile.lifeStatus = .alive
        #expect(invisibleTile.isFloating)
        #expect(!keptOpenPopupPidsRightNow().contains(TestApp.shared.pid))

        // Conversely, an intentional pin on an ALREADY-configured pop-up survives reload
        pinnedOrdinary.isSticky = true
        floatNewlyConfiguredScratchpadTiles(
            [editor, pinnedOrdinary, invisibleTile],
            previousScratchpadAppIds: [TestApp.shared.rawAppBundleId!],
        )
        #expect(pinnedOrdinary.isSticky)
        #expect(keptOpenPopupPidsRightNow().contains(TestApp.shared.pid))
    }

    @Test func testReactivatingTiledPopupInNativeFullscreenPreservesIntentionalTile() async throws {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let editor = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)
        let edge = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        _ = edge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(edge.parent is TilingContainer)
        #expect(isTemporarilyTiledPopup(edge.windowId))

        // Enter macOS native fullscreen, focus away to another app, then reactivate Edge while still in native fullscreen
        enterMacOsNativeUnconventionalState(window: edge, container: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)
        assertEquals(edge.layoutReason, .macos(prevParentKind: .tilingContainer))
        _ = editor.focusWindow()
        onNativeFocusChangedForScratchpads(from: edge, to: editor)
        onNativeFocusChangedForScratchpads(from: editor, to: edge)

        // Must keep its native fullscreen container, saved tiling return layout, and temporary-tile marker intact
        #expect(edge.parent is MacosFullscreenWindowsContainer)
        assertEquals(edge.layoutReason, .macos(prevParentKind: .tilingContainer))
        #expect(isTemporarilyTiledPopup(edge.windowId))

        // Exiting native fullscreen restores Edge back into its tile as an intentionally kept-open pop-up
        if case .macos(let prevKind) = edge.layoutReason {
            try await exitMacOsNativeUnconventionalState(window: edge, prevParentKind: prevKind, workspace: workspace, .nonCancellable)
        }
        #expect(edge.parent is TilingContainer)
        #expect(TestApp.shared.isPopupKeptOpen)
    }

    @Test func testTurningOffKeepOpenByWindowIdHidesInactiveBackgroundPopupWithoutDisturbingRemainingTile() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let editor = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)
        let savedRect = Rect(topLeftX: 120, topLeftY: 100, width: 640, height: 480)
        let edge1 = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, rect: savedRect, app: .shared)
        edge1.lastObservedFloatingRect = savedRect

        // Case 1: Unpinning an inactive pinned pop-up by window ID hides the pop-up app right away
        edge1.isSticky = true
        _ = editor.focusWindow()
        _ = await parseCommand("sticky off --window-id \(edge1.windowId)").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(!edge1.isSticky)
        #expect(TestApp.shared.isAppHidden)
        assertEquals(globalFocus.windowOrNil, editor)

        // Case 2: Floating an inactive pop-up's LAST tile by window ID hides the app and preserves pre-tiling frame
        TestApp.shared.isAppHidden = false
        _ = edge1.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(edge1.parent is TilingContainer)
        _ = editor.focusWindow()
        _ = await parseCommand("layout --window-id \(edge1.windowId) floating").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(edge1.isFloating)
        #expect(TestApp.shared.isAppHidden)
        #expect(hasPreTilingPopupFrame(edge1.windowId))
        assertEquals(globalFocus.windowOrNil, editor)
        assertEquals(workspace.mostRecentWindowInMruOrder, editor)

        // Case 3: Floating one tile by window ID when another sibling tile remains keeps the app visible & tiled
        TestApp.shared.isAppHidden = false
        let edge2 = TestWindow.new(id: 3, parent: workspace.floatingWindowsContainer, app: .shared)
        _ = edge1.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        _ = edge2.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        _ = editor.focusWindow()
        _ = await parseCommand("layout --window-id \(edge1.windowId) floating").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(edge1.isFloating)
        #expect(edge2.parent is TilingContainer)
        #expect(!TestApp.shared.isAppHidden)
        #expect(TestApp.shared.isPopupKeptOpen)
    }

    @Test func testRestoringMinimizedTiledPopupBeforeNormalizationPreservesTile() async throws {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let windowA = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, app: .shared)
        let windowB = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        _ = windowA.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(windowA.parent is TilingContainer)
        #expect(isTemporarilyTiledPopup(windowA.windowId))

        // Minimize A, focus floating sibling B, then deliver native focus to A (Dock restore) BEFORE normalizeLayoutReason runs
        enterMacOsNativeUnconventionalState(window: windowA, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        assertEquals(windowA.layoutReason, .macos(prevParentKind: .tilingContainer))
        #expect(windowA.prevTilingSlot != nil)
        _ = windowB.focusWindow()
        onNativeFocusChangedForScratchpads(from: windowB, to: windowA)

        // Must defer to normalizeLayoutReason instead of summoning A as floating and wiping its tile state
        #expect(windowA.parent is MacosMinimizedWindowsContainer)
        assertEquals(windowA.layoutReason, .macos(prevParentKind: .tilingContainer))
        #expect(windowA.prevTilingSlot != nil)
        #expect(isTemporarilyTiledPopup(windowA.windowId))
        #expect(shouldFocusPopupWindowInPlace(windowA))

        // When normalizeLayoutReason restores A from minimized, it returns to its tile intact
        if case .macos(let prevKind) = windowA.layoutReason {
            try await exitMacOsNativeUnconventionalState(
                window: windowA,
                prevParentKind: prevKind,
                workspace: workspaceAfterMinimized(windowA),
                .nonCancellable,
            )
        }
        #expect(windowA.parent is TilingContainer)
        #expect(TestApp.shared.isPopupKeptOpen)
    }

    @Test func testTiledPopupInNativeFullscreenIsKeptOpenAndFocusedInPlaceByCommands() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let edge = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, app: .shared)
        _ = edge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        enterMacOsNativeUnconventionalState(window: edge, container: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)

        // Intentionally tiled pop-up in native fullscreen stays kept-open and is focused in place by focus-app / scratchpad
        #expect(edge.isTemporarilyTiledPopupInNativeFullscreen)
        #expect(edge.isKeptOpenPopup)
        #expect(edge.isKeptOpenPopupRightNow)
        #expect(shouldFocusPopupWindowInPlace(edge))
        assertEquals(TestApp.shared.tiledPopupWindow, edge)
        #expect(keptOpenPopupPidsRightNow().contains(TestApp.shared.pid))

        // An ordinary (non-tiled) floating pop-up in native fullscreen is NOT kept-open, but is still focused in place
        let ordinaryPopup = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        enterMacOsNativeUnconventionalState(window: ordinaryPopup, container: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)
        #expect(!ordinaryPopup.isTemporarilyTiledPopupInNativeFullscreen)
        #expect(!ordinaryPopup.isKeptOpenPopup)
        #expect(shouldFocusPopupWindowInPlace(ordinaryPopup))
    }

    @Test func testClosingLastBackgroundTileHidesRemainingFloatingSibling() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let editor = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)
        let tiledEdge = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        let floatingSibling = TestWindow.new(id: 3, parent: workspace.floatingWindowsContainer, app: .shared)
        _ = tiledEdge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        _ = editor.focusWindow()

        // Closing the last tiled window while Editor is focused hides the remaining floating sibling right away
        let wasKeptOpen = tiledEdge.isKeptOpenPopup
        tiledEdge.unbindFromParent()
        recheckPopupKeepOpenAfterWindowRemoved(windowId: tiledEdge.windowId, app: TestApp.shared, wasKeptOpenPopup: wasKeptOpen)
        #expect(!isTemporarilyTiledPopup(tiledEdge.windowId))
        #expect(TestApp.shared.isAppHidden)
        #expect(floatingSibling.isFloating)

        // When another tiled sibling still remains, closing one tile keeps the app visible
        TestApp.shared.isAppHidden = false
        let tiledEdge2 = TestWindow.new(id: 4, parent: workspace.floatingWindowsContainer, app: .shared)
        let tiledEdge3 = TestWindow.new(id: 5, parent: workspace.floatingWindowsContainer, app: .shared)
        _ = tiledEdge2.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        _ = tiledEdge3.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        _ = editor.focusWindow()
        let wasKeptOpen2 = tiledEdge2.isKeptOpenPopup
        tiledEdge2.unbindFromParent()
        recheckPopupKeepOpenAfterWindowRemoved(windowId: tiledEdge2.windowId, app: TestApp.shared, wasKeptOpenPopup: wasKeptOpen2)
        #expect(!TestApp.shared.isAppHidden)
        #expect(TestApp.shared.isPopupKeptOpen)
    }

    @Test func testFocusPopupWindowInPlaceUnminimizesMinimizedTiledPopupWithoutDiscardingTile() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let edge = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, app: .shared)
        _ = edge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        enterMacOsNativeUnconventionalState(window: edge, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        assertEquals(edge.layoutReason, .macos(prevParentKind: .tilingContainer))
        #expect(edge.prevTilingSlot != nil)

        // Command-driven restore (`focus-app` / `scratchpad`) explicitly unminimizes via AX while keeping the saved tile
        #expect(shouldFocusPopupWindowInPlace(edge))
        let ok = await focusPopupWindowInPlace(edge)
        #expect(ok)
        assertEquals(edge.requestedNativeMinimized, false)
        #expect(edge.parent is MacosMinimizedWindowsContainer)
        assertEquals(edge.layoutReason, .macos(prevParentKind: .tilingContainer))
        #expect(edge.prevTilingSlot != nil)
        #expect(isTemporarilyTiledPopup(edge.windowId))
    }

    @Test func testNativeReactivationBeforeSyncWindowsOfAppPreservesParkedTileForSelfAndFloatingSibling() async throws {
        config.automaticallyUnhideMacosHiddenApps = false
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let editor = TestWindow.new(id: 1, parent: workspaceB.rootTilingContainer, app: .other)
        let windowA = TestWindow.new(id: 2, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let windowB = TestWindow.new(id: 3, parent: workspaceA.floatingWindowsContainer, app: .shared)
        _ = windowA.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(windowA.parent is TilingContainer)
        #expect(isTemporarilyTiledPopup(windowA.windowId))

        // Switch to B so Edge is hidden into MacosHiddenAppsWindowsContainer on A
        _ = editor.focusWindow()
        TestApp.shared.isAppHidden = true
        markTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid)
        try await syncWindowsOfApp(pid: TestApp.shared.pid, isHidden: true)
        #expect(windowA.parent is MacosHiddenAppsWindowsContainer)
        assertEquals(windowA.layoutReason, .macos(prevParentKind: .tilingContainer))
        #expect(windowB.parent is MacosHiddenAppsWindowsContainer)

        // Dock reactivation via updateFocusCache BEFORE async syncWindowsOfApp(isHidden: false) runs:
        // preserves parked tile A, and when syncWindowsOfApp catches up, focuses A and makes workspace A visible
        TestApp.shared.isAppHidden = false
        updateFocusCache(windowA)
        #expect(windowA.parent is MacosHiddenAppsWindowsContainer)
        assertEquals(windowA.layoutReason, .macos(prevParentKind: .tilingContainer))
        #expect(isTemporarilyTiledPopup(windowA.windowId))
        #expect(shouldFocusPopupWindowInPlace(windowA))

        // Same when floating sibling B receives native focus while tile A is still parked in MacosHiddenAppsWindowsContainer
        onNativeFocusChangedForScratchpads(from: editor, to: windowB)
        #expect(windowA.parent is MacosHiddenAppsWindowsContainer)
        assertEquals(windowA.layoutReason, .macos(prevParentKind: .tilingContainer))
        #expect(isTemporarilyTiledPopup(windowA.windowId))

        // When syncWindowsOfApp(isHidden: false) catches up, A returns tiled on A, B returns floating on A,
        // and A is adopted as globalFocus making workspace A visible
        try await syncWindowsOfApp(pid: TestApp.shared.pid, isHidden: false)
        #expect(windowA.parent is TilingContainer)
        assertEquals(windowA.nodeWorkspace, workspaceA)
        #expect(windowB.isFloating)
        assertEquals(windowB.nodeWorkspace, workspaceA)
        assertEquals(globalFocus.windowOrNil, windowA)
        assertEquals(globalFocus.workspace, workspaceA)
        #expect(workspaceA.isVisible)

        // Also verify `focus --window-id` during the same race window (marker already cleared synchronously on activation,
        // before async syncWindowsOfApp runs) restores both the parked tile AND parked floating sibling in place on A
        for target in [windowA, windowB] {
            _ = editor.focusWindow()
            TestApp.shared.isAppHidden = true
            markTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid)
            try await syncWindowsOfApp(pid: TestApp.shared.pid, isHidden: true)
            // Simulate synchronous activation clearing the marker & hidden flag before syncWindowsOfApp runs
            clearTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid)
            TestApp.shared.isAppHidden = false
            #expect(windowA.parent is MacosHiddenAppsWindowsContainer)
            #expect(windowB.parent is MacosHiddenAppsWindowsContainer)

            let result = await parseCommand("focus --window-id \(target.windowId)").cmdOrDie.run(.defaultEnv, .emptyStdin)
            assertEquals(result.exitCode.rawValue, 0)
            #expect(windowA.parent is TilingContainer)
            assertEquals(windowA.nodeWorkspace, workspaceA)
            #expect(windowB.isFloating)
            assertEquals(windowB.nodeWorkspace, workspaceA)
            assertEquals(globalFocus.windowOrNil, target)
            assertEquals(globalFocus.workspace, workspaceA)
            #expect(workspaceA.isVisible)
        }
    }

    @Test func testTiledNativeFullscreenPopupPreservesInvisibleWorkspaceRestoreMarkerAcrossAutomaticHide() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let editor = TestWindow.new(id: 1, parent: workspaceB.rootTilingContainer, app: .other)
        let edge = TestWindow.new(id: 2, parent: workspaceA.floatingWindowsContainer, app: .shared)
        _ = edge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        enterMacOsNativeUnconventionalState(window: edge, container: workspaceA.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)
        #expect(edge.isTemporarilyTiledPopupInFullscreenContainer)

        // Switch away to workspace B so workspace A becomes invisible
        _ = editor.focusWindow()
        #expect(!workspaceA.isVisible)
        #expect(shouldPreserveTiledPopupAcrossAutomaticHide(of: TestApp.shared))

        // After automatic hide, the restore marker remains recognized so returning to A auto-unhides Edge
        TestApp.shared.isAppHidden = true
        markTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid)
        #expect(edge.isTiledPopupHiddenForInvisibleWorkspace)
        #expect(edge.isKeptOpenPopup)
    }

    @Test func testRestoringMinimizedTileWhileSiblingIsPinnedNeverCreatesStickyTile() async throws {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let windowA = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, app: .shared)
        let windowB = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        _ = windowA.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        enterMacOsNativeUnconventionalState(window: windowA, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        assertEquals(windowA.layoutReason, .macos(prevParentKind: .tilingContainer))

        // Pinning sibling B normalizes minimized A's saved tiling return layout to floating
        _ = windowB.focusWindow()
        _ = await parseCommand("sticky on").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(windowB.isSticky)
        assertEquals(windowA.layoutReason, .macos(prevParentKind: .floatingWindowsContainer))
        #expect(!isTemporarilyTiledPopup(windowA.windowId))

        // Even with a stale `.tilingContainer` return reason, restoring A from Dock before normalizeLayoutReason
        // defers to normalization and reconciles A as floating + sticky (never a sticky tile)
        windowA.layoutReason = .macos(prevParentKind: .tilingContainer)
        onNativeFocusChangedForScratchpads(from: windowB, to: windowA)
        #expect(windowA.parent is MacosMinimizedWindowsContainer)
        #expect(!windowA.isSticky)

        if case .macos(let prevKind) = windowA.layoutReason {
            try await exitMacOsNativeUnconventionalState(
                window: windowA,
                prevParentKind: prevKind,
                workspace: workspaceAfterMinimized(windowA),
                .nonCancellable,
            )
        }
        #expect(windowA.isFloating)
        #expect(windowA.isSticky)
        #expect(!(windowA.parent is TilingContainer))
        assertEquals(windowA.layoutReason, .standard)
    }

    @Test func testMinimizedHiddenPinnedPopupPreservesPinAndUnminimizesInPlace() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let editor = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)
        let edge = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        edge.isSticky = true
        enterMacOsNativeUnconventionalState(window: edge, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)

        // Focus another app so the minimized pinned app gets auto-hidden
        _ = editor.focusWindow()
        TestApp.shared.isAppHidden = true

        // Summoning via focus-app / scratchpad recognizes the minimized window's own pin, unhides, and requests AX unminimize
        #expect(shouldFocusPopupWindowInPlace(edge))
        #expect(await focusPopupWindowInPlace(edge))
        #expect(!TestApp.shared.isAppHidden)
        assertEquals(edge.requestedNativeMinimized, false)
        #expect(edge.isSticky)
        #expect(edge.parent is MacosMinimizedWindowsContainer)

        // Native focus arriving from Dock restore before normalization also preserves the minimized container and pin
        onNativeFocusChangedForScratchpads(from: editor, to: edge)
        #expect(edge.isSticky)
        #expect(edge.parent is MacosMinimizedWindowsContainer)
    }

    @Test func testInvisibleWorkspaceNonStickySiblingCornerHidesAndMinimizedTileRejoinsMovedSibling() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        _ = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .other)
        _ = TestWindow.new(id: 2, parent: workspaceB.rootTilingContainer, app: .other)
        let tile1 = TestWindow.new(id: 3, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let tile2 = TestWindow.new(id: 4, parent: workspaceA.floatingWindowsContainer, app: .shared)
        _ = tile1.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        _ = tile2.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)

        // Minimize tile1 on A, then move tile2 to B: restoring tile1 reconciles it onto B alongside tile2
        enterMacOsNativeUnconventionalState(window: tile1, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        _ = tile2.focusWindow()
        _ = await parseCommand("move-node-to-workspace --focus-follows-window b").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(tile2.nodeWorkspace, workspaceB)
        assertEquals(workspaceAfterMinimized(tile1), workspaceB)

        // Even if a non-sticky pop-up window sits on an invisible workspace while a sibling keeps the app open on a
        // visible workspace, it is corner-hidden rather than left on screen over the visible workspace
        assertEquals(
            actionForWindowOnInvisibleWorkspace(
                isInHiddenAppsContainer: false,
                isAppHidden: false,
                isScratchpad: true,
                isFocusedApp: false,
                isPopupKeptOpen: true,
                isSticky: false,
            ),
            .hideInCorner,
        )
    }

    @Test func testUnpinningAndPinToTileClearStickyOnNativeFullscreenSibling() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let windowA = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, app: .shared)
        let windowB = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        windowA.isSticky = true
        windowB.isSticky = true
        enterMacOsNativeUnconventionalState(window: windowA, container: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)

        // Unpinning B clears isSticky on fullscreen sibling A without removing A from fullscreen
        _ = windowB.focusWindow()
        _ = await parseCommand("sticky off").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(!windowB.isSticky)
        #expect(!windowA.isSticky)
        #expect(windowA.parent is MacosFullscreenWindowsContainer)

        // Transitioning B from Pin to Tile also clears isSticky on fullscreen sibling A without removing A from fullscreen
        windowA.isSticky = true
        windowB.isSticky = true
        _ = windowB.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(windowB.parent is TilingContainer)
        #expect(!windowA.isSticky)
        #expect(windowA.parent is MacosFullscreenWindowsContainer)
    }

    @Test func testPinnedPopupInNativeFullscreenIsSelectedAsKeptOpenCandidateAndStaysInFullscreen() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        _ = TestWindow.new(id: 1, parent: workspaceB.rootTilingContainer, app: .other)
        let edge = TestWindow.new(id: 2, parent: workspaceA.floatingWindowsContainer, app: .shared)
        edge.isSticky = true
        enterMacOsNativeUnconventionalState(window: edge, container: workspaceA.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)

        // Shortcut / focus-app candidate selection recognizes pinned native-fullscreen window so shortcut shows HUD instead of hiding
        #expect(edge.isPinnedPopupCandidate)
        assertEquals(selectKeptOpenPopupWindow(from: [edge]), edge)
        #expect(edge.isKeptOpenPopup)

        // Focusing in place from another workspace keeps the pinned window inside MacosFullscreenWindowsContainer
        _ = workspaceB.focusWorkspace()
        #expect(await focusPopupWindowInPlace(edge))
        #expect(edge.parent is MacosFullscreenWindowsContainer)
        #expect(edge.isSticky)
    }

    @Test func testMinimizingLastBackgroundTileHidesFloatingSiblingWithoutClearingMinimizedTileState() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let editor = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)
        let tiledEdge = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        let floatingSibling = TestWindow.new(id: 3, parent: workspace.floatingWindowsContainer, app: .shared)
        _ = tiledEdge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        _ = editor.focusWindow()

        // Minimizing the last background tile hides the inactive floating sibling while preserving tile state on minimized window
        enterMacOsNativeUnconventionalState(window: tiledEdge, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        #expect(TestApp.shared.isAppHidden)
        #expect(floatingSibling.isFloating)
        #expect(tiledEdge.parent is MacosMinimizedWindowsContainer)
        assertEquals(tiledEdge.layoutReason, .macos(prevParentKind: .tilingContainer))
        #expect(tiledEdge.prevTilingSlot != nil)
        #expect(isTemporarilyTiledPopup(tiledEdge.windowId))

        // When another tiled sibling still remains on the workspace, minimizing one tile keeps the app visible
        TestApp.shared.isAppHidden = false
        let tiledEdge2 = TestWindow.new(id: 4, parent: workspace.floatingWindowsContainer, app: .shared)
        let tiledEdge3 = TestWindow.new(id: 5, parent: workspace.floatingWindowsContainer, app: .shared)
        _ = tiledEdge2.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        _ = tiledEdge3.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        _ = editor.focusWindow()
        enterMacOsNativeUnconventionalState(window: tiledEdge2, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        #expect(!TestApp.shared.isAppHidden)
        #expect(TestApp.shared.isPopupKeptOpen)
    }

    @Test func testLeavingPopupPermanentlyClearsMinimizedAndFullscreenSiblingPinsWithoutMovingThem() {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let minimizedSibling = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, app: .shared)
        let fullscreenSibling = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        minimizedSibling.isSticky = true
        fullscreenSibling.isSticky = true
        enterMacOsNativeUnconventionalState(window: minimizedSibling, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)
        enterMacOsNativeUnconventionalState(window: fullscreenSibling, container: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)

        resetMinimizedPopupWindows(pid: TestApp.shared.pid, clearTilingLayout: false)
        resetFullscreenPopupWindows(pid: TestApp.shared.pid, clearSticky: true, clearTilingLayout: false)
        #expect(!minimizedSibling.isSticky)
        #expect(!fullscreenSibling.isSticky)
        #expect(minimizedSibling.parent is MacosMinimizedWindowsContainer)
        #expect(fullscreenSibling.parent is MacosFullscreenWindowsContainer)
    }

    @Test func testInvisibleNativeFullscreenPinnedPopupRetainsHideExemptionAcrossSpaces() {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let editor = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)
        let edge = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        edge.isSticky = true
        enterMacOsNativeUnconventionalState(window: edge, container: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)

        // Switching back to the desktop Space causes AX to mark the native-fullscreen window `.invisible`:
        // its PID must stay in `keptOpenPopupPidsRightNow()` so activating another app never auto-hides it
        edge.lifeStatus = .invisible
        _ = editor.focusWindow()
        #expect(keptOpenPopupPidsRightNow().contains(TestApp.shared.pid))
        #expect(edge.isKeptOpenPopupRightNow)
        #expect(TestApp.shared.isPopupKeptOpen)
        #expect(TestApp.shared.isPopupKeptOpenOnAnyWorkspace)

        // Once closed (`.dead`), it no longer exempts the app
        edge.lifeStatus = .dead
        #expect(!keptOpenPopupPidsRightNow().contains(TestApp.shared.pid))
    }

    @Test func testPinningSiblingNormalizesFullscreenFormerTileReturnLayout() async throws {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let windowA = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, app: .shared)
        let windowB = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        _ = windowA.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        enterMacOsNativeUnconventionalState(window: windowA, container: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)
        assertEquals(windowA.layoutReason, .macos(prevParentKind: .tilingContainer))
        #expect(isTemporarilyTiledPopup(windowA.windowId))

        // Pinning floating sibling B clears A's tile marker and normalizes A's return layout without removing A from fullscreen
        _ = windowB.focusWindow()
        _ = await parseCommand("sticky on").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(windowB.isSticky)
        #expect(windowA.parent is MacosFullscreenWindowsContainer)
        #expect(!isTemporarilyTiledPopup(windowA.windowId))
        assertEquals(windowA.layoutReason, .macos(prevParentKind: .floatingWindowsContainer))
        #expect(windowA.prevTilingSlot == nil)

        // Unpinning B before A exits fullscreen means A returns floating (not re-tiled) upon exiting fullscreen
        _ = await parseCommand("sticky off").cmdOrDie.run(.defaultEnv, .emptyStdin)
        if case .macos(let prevKind) = windowA.layoutReason {
            try await exitMacOsNativeUnconventionalState(window: windowA, prevParentKind: prevKind, workspace: workspace, .nonCancellable)
        }
        #expect(windowA.isFloating)
        #expect(!windowA.isSticky)
        #expect(!TestApp.shared.isPopupKeptOpen)
    }

    @Test func testInvisibleNativeFullscreenTilePreventsShortcutDismissAndAutoUnhidesOnWorkspaceReturn() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let editorA = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .other)
        let editorB = TestWindow.new(id: 2, parent: workspaceB.rootTilingContainer, app: .other)
        let fullscreenTile = TestWindow.new(id: 3, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let floatingSibling = TestWindow.new(id: 4, parent: workspaceA.floatingWindowsContainer, app: .shared)

        _ = fullscreenTile.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        enterMacOsNativeUnconventionalState(window: fullscreenTile, container: workspaceA.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)
        fullscreenTile.lifeStatus = .invisible

        // Focusing floating sibling on the desktop Space: shortcut sees app-wide tiled state and shows HUD instead of dismissing
        _ = floatingSibling.focusWindow()
        assertEquals(focusedKeptOpenPopupKind(of: TestApp.shared), .tiled)
        #expect(shouldFocusPopupWindowInPlace(floatingSibling))

        // Switch from A to B while the fullscreen tile is `.invisible`: automatic hide preserves the restore marker
        _ = editorB.focusWindow()
        #expect(!workspaceA.isVisible)
        #expect(shouldPreserveTiledPopupAcrossAutomaticHide(of: TestApp.shared))
        TestApp.shared.isAppHidden = true
        markTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid)

        // Returning to workspace A triggers auto-unhide even though the fullscreen tile is `.invisible`
        _ = editorA.focusWindow()
        #expect(workspaceA.isVisible)
        #expect(shouldAutoUnhideTiledPopupOnVisibleWorkspace(fullscreenTile))
    }

    @Test func testNewDesktopWindowInheritsPinFromInvisibleNativeFullscreenPinnedWindow() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        _ = workspace.focusWorkspace()
        let fullscreenPinned = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, app: .shared)
        fullscreenPinned.isSticky = true
        enterMacOsNativeUnconventionalState(window: fullscreenPinned, container: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)
        fullscreenPinned.lifeStatus = .invisible

        #expect(TestApp.shared.hasPinnedPopupWindow)
        let newDesktopWindow = TestWindow.new(id: 2, parent: workspace.rootTilingContainer, app: .shared)
        await runOnWindowDetected(ifConventional: newDesktopWindow)
        #expect(newDesktopWindow.isFloating)
        #expect(newDesktopWindow.isSticky)
        _ = newDesktopWindow.focusWindow()
        assertEquals(focusedKeptOpenPopupKind(of: TestApp.shared), .pinned)
    }

    @Test func testPinnedDesktopPopupMarkedInvisibleOnOtherSpaceRetainsHideExemption() {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let editor = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)
        let edge = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        edge.isSticky = true

        // Switching to another native macOS Space marks the pinned desktop floating window `.invisible`:
        // it must stay in `keptOpenPopupPidsRightNow()` while staying excluded from focusable candidate selection
        edge.lifeStatus = .invisible
        _ = editor.focusWindow()
        #expect(keptOpenPopupPidsRightNow().contains(TestApp.shared.pid))
        #expect(edge.isKeptOpenPopupRightNow)
        #expect(TestApp.shared.hasPinnedPopupWindow)
        #expect(!edge.isPinnedPopupCandidate)

        // Once closed (`.dead`), it no longer exempts the app
        edge.lifeStatus = .dead
        #expect(!keptOpenPopupPidsRightNow().contains(TestApp.shared.pid))
    }

    @Test func testShortcutDoesNotDismissKeptOpenAppAfterClickingDesktop() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let fullscreenTile = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, app: .shared)
        let floatingSibling = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        _ = fullscreenTile.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        enterMacOsNativeUnconventionalState(window: fullscreenTile, container: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)
        fullscreenTile.lifeStatus = .invisible

        // Floating sibling holds AeroSpace focus, then user clicks Desktop (Finder pid 99999 frontmost):
        // shortcut must NOT dismiss the kept-open app; it should fall through to focusing the live sibling in place
        _ = floatingSibling.focusWindow()
        assertEquals(focusedKeptOpenPopupKind(of: TestApp.shared, frontmostPid: 99999), nil)
        #expect(!shouldDismissPopupOnShortcut(app: TestApp.shared, frontmostPid: 99999))
        #expect(shouldFocusPopupWindowInPlace(floatingSibling))

        // Normal (non-kept-open) pop-up dismisses only when effectively frontmost
        returnKeptOpenPopupToPopupMode(pid: TestApp.shared.pid, frontmostPid: TestApp.shared.pid)
        #expect(shouldDismissPopupOnShortcut(app: TestApp.shared, frontmostPid: TestApp.shared.pid))
        #expect(!shouldDismissPopupOnShortcut(app: TestApp.shared, frontmostPid: 99999))
    }

    @Test func testFloatingLastVisibleTileOnWorkspaceBPreservesRestoreMarkerForFullscreenTileOnWorkspaceA() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let editorA = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .other)
        let editorB = TestWindow.new(id: 2, parent: workspaceB.rootTilingContainer, app: .other)
        let tileA = TestWindow.new(id: 3, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let tileB = TestWindow.new(id: 4, parent: workspaceA.floatingWindowsContainer, app: .shared)

        // Tile both windows on A, put tileA in native fullscreen, and move tileB to workspace B
        _ = tileA.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        enterMacOsNativeUnconventionalState(window: tileA, container: workspaceA.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)
        _ = tileB.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        _ = await parseCommand("move-node-to-workspace --focus-follows-window b").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(tileA.nodeWorkspace, workspaceA)
        assertEquals(tileB.nodeWorkspace, workspaceB)

        // With B visible and editorB focused, float tileB by window ID:
        // hides the inactive app automatically AND preserves the invisible-workspace restore marker for tileA on A
        _ = editorB.focusWindow()
        _ = await parseCommand("layout --window-id \(tileB.windowId) floating").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(tileB.isFloating)
        #expect(TestApp.shared.isAppHidden)
        #expect(isTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid))
        #expect(tileA.isTiledPopupHiddenForInvisibleWorkspace)

        // Returning to workspace A triggers auto-unhide for tileA
        _ = editorA.focusWindow()
        #expect(workspaceA.isVisible)
        #expect(shouldAutoUnhideTiledPopupOnVisibleWorkspace(tileA))
    }

    @Test func testInvisibleDesktopTiledPopupRetainsKeepOpenProtectionAcrossNativeSpaces() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let editor = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)
        let edge = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        _ = edge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(edge.parent is TilingContainer)
        #expect(isTemporarilyTiledPopup(edge.windowId))

        // Switching native macOS Spaces while workspace A remains selected marks the desktop tile `.invisible`:
        // it must retain keep-open hide exemption while remaining excluded from focusable candidate selection
        edge.lifeStatus = .invisible
        _ = editor.focusWindow()
        #expect(keptOpenPopupPidsRightNow().contains(TestApp.shared.pid))
        #expect(edge.isKeptOpenPopupRightNow)
        #expect(TestApp.shared.isPopupKeptOpen)
        #expect(!edge.isTiledPopupCandidate)

        // Once closed (`.dead`), it no longer exempts the app
        edge.lifeStatus = .dead
        #expect(!keptOpenPopupPidsRightNow().contains(TestApp.shared.pid))
    }

    @Test func testUnpinningAndPinToTileClearStickyOnInvisibleDesktopSibling() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        _ = TestWindow.new(id: 1, parent: workspaceB.rootTilingContainer, app: .other)
        let visibleEdge = TestWindow.new(id: 2, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let invisibleSibling = TestWindow.new(id: 3, parent: workspaceB.floatingWindowsContainer, app: .shared)
        visibleEdge.isSticky = true
        invisibleSibling.isSticky = true
        invisibleSibling.lifeStatus = .invisible

        // Unpinning the visible window clears sticky on the `.invisible` sibling on another Space without relocating it
        _ = visibleEdge.focusWindow()
        _ = await parseCommand("sticky off").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(!visibleEdge.isSticky)
        #expect(!invisibleSibling.isSticky)
        assertEquals(invisibleSibling.nodeWorkspace, workspaceB)
        #expect(!TestApp.shared.isPopupKeptOpen)
        #expect(!keptOpenPopupPidsRightNow().contains(TestApp.shared.pid))

        // Pin -> Tile on the visible window also clears sticky on the `.invisible` sibling without relocating it
        visibleEdge.isSticky = true
        invisibleSibling.isSticky = true
        _ = visibleEdge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(visibleEdge.parent is TilingContainer)
        #expect(!invisibleSibling.isSticky)
        assertEquals(invisibleSibling.nodeWorkspace, workspaceB)
    }

    @Test func testNativeHideOfNativeFullscreenPopupFallsBackToOtherWindowWithoutReactivating() async {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let editor = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)
        let edge = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)
        _ = editor.focusWindow()
        _ = edge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        enterMacOsNativeUnconventionalState(window: edge, container: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)
        _ = edge.focusWindow()

        // Dock Hide / Cmd-H on the native-fullscreen pop-up must mark it hidden and fall back to editor (never reactivating edge)
        TestApp.shared.isAppHidden = true
        let next = handleNativePopupHide(pid: TestApp.shared.pid, focusedWorkspace: workspace, wasAlreadyHiddenByAeroSpace: false)
        #expect(edge.isHiddenPopup)
        #expect(!isTemporarilyTiledPopup(edge.windowId))
        assertEquals(next?.windowOrNil, editor)
        assertEquals(globalFocus.windowOrNil, editor)
    }

    @Test func testMovingParkedHiddenTiledPopupByWindowIdPreservesBothTilesOnDestinationWorkspace() async throws {
        config.automaticallyUnhideMacosHiddenApps = false
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let editorB = TestWindow.new(id: 1, parent: workspaceB.rootTilingContainer, app: .other)
        let tile1 = TestWindow.new(id: 2, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let tile2 = TestWindow.new(id: 3, parent: workspaceA.floatingWindowsContainer, app: .shared)
        _ = tile1.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        _ = tile2.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)

        // Switch to B so both tiled pop-ups are hidden into A's hidden-apps container
        _ = editorB.focusWindow()
        TestApp.shared.isAppHidden = true
        markTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid)
        try await syncWindowsOfApp(pid: TestApp.shared.pid, isHidden: true)
        #expect(tile1.parent is MacosHiddenAppsWindowsContainer)
        #expect(tile2.parent is MacosHiddenAppsWindowsContainer)

        // Move tile1 to workspace C by window ID: both parked tiles move to C's hidden-apps container with tiling intent intact
        let result = await parseCommand("move-node-to-workspace --window-id \(tile1.windowId) c").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        let workspaceC = Workspace.get(byName: "c")
        #expect(tile1.parent is MacosHiddenAppsWindowsContainer)
        #expect(tile2.parent is MacosHiddenAppsWindowsContainer)
        assertEquals(tile1.nodeWorkspace, workspaceC)
        assertEquals(tile2.nodeWorkspace, workspaceC)
        #expect(isTemporarilyTiledPopup(tile1.windowId))
        #expect(isTemporarilyTiledPopup(tile2.windowId))
        assertEquals(tile1.layoutReason, .macos(prevParentKind: .tilingContainer))
        assertEquals(tile2.layoutReason, .macos(prevParentKind: .tilingContainer))

        // When C later becomes visible and syncWindowsOfApp restores them, both return tiled on C
        TestApp.shared.isAppHidden = false
        try await syncWindowsOfApp(pid: TestApp.shared.pid, isHidden: false)
        #expect(tile1.parent is TilingContainer)
        #expect(tile2.parent is TilingContainer)
        assertEquals(tile1.nodeWorkspace, workspaceC)
        assertEquals(tile2.nodeWorkspace, workspaceC)
    }

    @Test func testResizeScratchpadWindowInPlaceUpdatesSavedFrameForNativeFullscreenTile() async throws {
        let initialPad = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let resizedPad = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 45, heightPercent: 55)
        config.scratchpads["edge"] = initialPad
        let workspace = Workspace.get(byName: "a")
        let startRect = Rect(topLeftX: 120, topLeftY: 100, width: 640, height: 480)
        let edge = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: startRect, app: .shared)
        edge.lastObservedFloatingRect = startRect
        _ = edge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        enterMacOsNativeUnconventionalState(window: edge, container: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)
        let fullscreenRect = Rect(topLeftX: 0, topLeftY: 0, width: 1920, height: 1080)
        edge.setAxFrame(fullscreenRect.topLeftCorner, fullscreenRect.size)

        // Adjusting size slider while tiled in native fullscreen must NOT resize the fullscreen window,
        // and must update the saved pre-tiling frame for when it later floats back
        config.scratchpads["edge"] = resizedPad
        resizeScratchpadWindowInPlace(edge, to: resizedPad, in: workspace)
        assertEquals(try? await edge.getAxRect(.nonCancellable)?.size, fullscreenRect.size)

        // Exit fullscreen -> returns tiled -> float back -> gets the updated resizedPad dimensions
        if case .macos(let prevKind) = edge.layoutReason {
            try await exitMacOsNativeUnconventionalState(window: edge, prevParentKind: prevKind, workspace: workspace, .nonCancellable)
        }
        #expect(edge.parent is TilingContainer)
        _ = edge.focusWindow()
        _ = await parseCommand("layout floating").cmdOrDie.run(.defaultEnv, .emptyStdin)
        let expectedSize = scratchpadFrame(resizedPad, monitorVisibleRect: workspace.workspaceMonitorInfo.visibleRect).size
        assertEquals(try? await edge.getAxRect(.nonCancellable)?.size, expectedSize)
    }

    @Test func testTilingHiddenFloatingSiblingOnInvisibleWorkspacePreservesRestoreMarker() async {
        config.automaticallyUnhideMacosHiddenApps = true
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let editorA = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer, app: .other)
        let editorB = TestWindow.new(id: 2, parent: workspaceB.rootTilingContainer, app: .other)
        let tile1 = TestWindow.new(id: 3, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let floatingSibling = TestWindow.new(id: 4, parent: workspaceA.floatingWindowsContainer, app: .shared)

        _ = tile1.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        _ = editorB.focusWindow()
        TestApp.shared.isAppHidden = true
        markTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid)

        // Tiling the hidden floating sibling by window ID while workspace A is invisible must keep the restore marker
        let result = await parseCommand("layout --window-id \(floatingSibling.windowId) tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        #expect(floatingSibling.parent is TilingContainer)
        #expect(isTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid))

        // Returning to workspace A triggers auto-unhide for both tiles
        _ = editorA.focusWindow()
        #expect(shouldAutoUnhideTiledPopupOnVisibleWorkspace(tile1))
        #expect(shouldAutoUnhideTiledPopupOnVisibleWorkspace(floatingSibling))
    }

    @Test func testMovingParkedFloatingSiblingWithFocusFollowsWindowFocusesAddressedWindowAndKeepsTile() async throws {
        config.automaticallyUnhideMacosHiddenApps = false
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let editorB = TestWindow.new(id: 1, parent: workspaceB.rootTilingContainer, app: .other)
        let tiledEdge = TestWindow.new(id: 2, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let floatingSibling = TestWindow.new(id: 3, parent: workspaceA.floatingWindowsContainer, app: .shared)
        _ = tiledEdge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)

        // Switch to B so both windows are parked in A's hidden-apps container
        _ = editorB.focusWindow()
        TestApp.shared.isAppHidden = true
        markTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid)
        try await syncWindowsOfApp(pid: TestApp.shared.pid, isHidden: true)

        // Moving the parked floating sibling to C with --focus-follows-window restores the app in place,
        // keeps tiledEdge tiled on C, and focuses floatingSibling specifically (not tiledEdge)
        let result = await parseCommand(
            "move-node-to-workspace --window-id \(floatingSibling.windowId) --focus-follows-window c",
        ).cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        let workspaceC = Workspace.get(byName: "c")
        #expect(!TestApp.shared.isAppHidden)
        #expect(workspaceC.isVisible)
        assertEquals(globalFocus.windowOrNil, floatingSibling)
        assertEquals(globalFocus.workspace, workspaceC)
        #expect(floatingSibling.isFloating)
        #expect(tiledEdge.parent is TilingContainer)
        assertEquals(tiledEdge.nodeWorkspace, workspaceC)
    }

    @Test func testReturnToPopupWhileNativeFullscreenRestoresPreTilingFrameOnFullscreenExit() async throws {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let savedRect = Rect(topLeftX: 140, topLeftY: 110, width: 600, height: 440)
        let edge = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: savedRect, app: .shared)
        edge.lastObservedFloatingRect = savedRect
        _ = edge.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        enterMacOsNativeUnconventionalState(window: edge, container: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)
        edge.setAxFrame(Point(x: 0, y: 0), CGSize(width: 1920, height: 1080))

        // Return to Pop-up while focused in native fullscreen, then exit native fullscreen without changing focus
        returnKeptOpenPopupToPopupMode(pid: TestApp.shared.pid)
        assertEquals(edge.layoutReason, .macos(prevParentKind: .floatingWindowsContainer))
        #expect(hasPreTilingPopupFrame(edge.windowId))

        if case .macos(let prevKind) = edge.layoutReason {
            try await exitMacOsNativeUnconventionalState(window: edge, prevParentKind: prevKind, workspace: workspace, .nonCancellable)
        }
        #expect(edge.isFloating)
        #expect(!hasPreTilingPopupFrame(edge.windowId))
        let restored = try #require(try await edge.getAxRect(.nonCancellable))
        assertEquals(restored.topLeftCorner, savedRect.topLeftCorner)
        assertEquals(restored.size, savedRect.size)
    }

    @Test func testDeferredPreTilingFrameRestoreOnMacosNativeFullscreenOff() async throws {
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let savedRect = Rect(topLeftX: 140, topLeftY: 110, width: 600, height: 440)
        let fullscreenRect = Rect(topLeftX: 0, topLeftY: 0, width: 1920, height: 1080)

        // Path A: AX reports `.nativeFullscreen` before transitioning to `.normal`
        let edgeA = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, rect: savedRect, app: .shared)
        edgeA.lastObservedFloatingRect = savedRect
        _ = edgeA.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        edgeA.isFullscreen = true
        enterMacOsNativeUnconventionalState(window: edgeA, container: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)
        edgeA.setAxFrame(fullscreenRect.topLeftCorner, fullscreenRect.size)
        returnKeptOpenPopupToPopupMode(pid: TestApp.shared.pid)
        guard case .macos(let prevKindA) = edgeA.layoutReason else {
            Issue.record("Expected .macos layoutReason")
            return
        }
        try await exitMacOsNativeUnconventionalState(
            window: edgeA,
            prevParentKind: prevKindA,
            workspace: workspace,
            .nonCancellable,
            restorePopupFrameNow: false,
        )
        // Frame must NOT be set synchronously (so setNativeFullscreen(false) is not cancelled); isFullscreen is cleared
        #expect(edgeA.isFloating)
        #expect(!edgeA.isFullscreen)
        #expect(hasPreTilingPopupFrame(edgeA.windowId))
        assertEquals(try? await edgeA.getAxRect(.nonCancellable)?.size, fullscreenRect.size)

        // Refresh while macOS is still exiting native fullscreen re-parks edgeA without losing its saved frame
        try await _normalizeLayoutReason(workspace: workspace, windows: [edgeA], [edgeA.windowId: .nativeFullscreen], [:])
        #expect(edgeA.parent is MacosFullscreenWindowsContainer)
        #expect(hasPreTilingPopupFrame(edgeA.windowId))

        // Once AX reports `.normal`, edgeA exits to floating and restores savedRect
        try await _normalizeLayoutReason(workspace: workspace, windows: [edgeA], [edgeA.windowId: .normal], [:])
        #expect(edgeA.isFloating)
        #expect(!hasPreTilingPopupFrame(edgeA.windowId))
        let restoredA = try #require(try await edgeA.getAxRect(.nonCancellable))
        assertEquals(restoredA.topLeftCorner, savedRect.topLeftCorner)
        assertEquals(restoredA.size, savedRect.size)

        // Path B: AX already reports `.normal` on the first refresh after `macos-native-fullscreen off` (while layoutReason == .standard)
        let edgeB = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, rect: savedRect, app: .shared)
        edgeB.lastObservedFloatingRect = savedRect
        _ = edgeB.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        enterMacOsNativeUnconventionalState(window: edgeB, container: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: 1)
        edgeB.setAxFrame(fullscreenRect.topLeftCorner, fullscreenRect.size)
        returnKeptOpenPopupToPopupMode(pid: TestApp.shared.pid)
        guard case .macos(let prevKindB) = edgeB.layoutReason else {
            Issue.record("Expected .macos layoutReason")
            return
        }
        try await exitMacOsNativeUnconventionalState(
            window: edgeB,
            prevParentKind: prevKindB,
            workspace: workspace,
            .nonCancellable,
            restorePopupFrameNow: false,
        )
        #expect(edgeB.layoutReason == .standard)
        #expect(hasPreTilingPopupFrame(edgeB.windowId))
        assertEquals(try? await edgeB.getAxRect(.nonCancellable)?.size, fullscreenRect.size)

        try await _normalizeLayoutReason(workspace: workspace, windows: [edgeB], [edgeB.windowId: .normal], [:])
        #expect(edgeB.isFloating)
        #expect(!hasPreTilingPopupFrame(edgeB.windowId))
        let restoredB = try #require(try await edgeB.getAxRect(.nonCancellable))
        assertEquals(restoredB.topLeftCorner, savedRect.topLeftCorner)
        assertEquals(restoredB.size, savedRect.size)
    }

    @Test func testKeepOpenCommandsOnDismissedPopupUnhideAndSurviveNextShortcut() async {
        config.automaticallyUnhideMacosHiddenApps = true
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspace = Workspace.get(byName: "a")
        let editor = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, app: .other)
        let edge = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .shared)

        // Dismiss single-window pop-up on the visible workspace
        _ = editor.focusWindow()
        TestApp.shared.isAppHidden = true
        clearTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid)

        // 1. `layout --window-id <id> tiling` unhides the app and makes it a kept-open candidate for the next shortcut
        let tileResult = await parseCommand("layout --window-id \(edge.windowId) tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(tileResult.exitCode.rawValue, 0)
        #expect(!TestApp.shared.isAppHidden)
        #expect(edge.parent is TilingContainer)
        #expect(isTemporarilyTiledPopup(edge.windowId))
        assertEquals(selectKeptOpenPopupWindow(from: [edge]), edge)
        #expect(shouldFocusPopupWindowInPlace(edge))
        _ = await focusPopupWindowInPlace(edge, hideOtherPopups: false)
        assertEquals(globalFocus.windowOrNil, edge)
        #expect(edge.parent is TilingContainer)
        #expect(isTemporarilyTiledPopup(edge.windowId))

        // Return to pop-up and dismiss again
        returnKeptOpenPopupToPopupMode(pid: TestApp.shared.pid, frontmostPid: TestApp.other.pid)
        _ = editor.focusWindow()
        TestApp.shared.isAppHidden = true

        // 2. `sticky --window-id <id> on` unhides the app and makes it a pinned kept-open candidate for the next shortcut
        let pinResult = await parseCommand("sticky --window-id \(edge.windowId) on").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(pinResult.exitCode.rawValue, 0)
        #expect(!TestApp.shared.isAppHidden)
        #expect(edge.isSticky)
        assertEquals(selectKeptOpenPopupWindow(from: [edge]), edge)
        #expect(shouldFocusPopupWindowInPlace(edge))
        _ = await focusPopupWindowInPlace(edge, hideOtherPopups: false)
        assertEquals(globalFocus.windowOrNil, edge)
        #expect(edge.isSticky)
    }

    @Test func testMovingWindowWhileParkedTiledSiblingAlreadyMarkedUnhiddenPreservesSiblingTile() async throws {
        config.automaticallyUnhideMacosHiddenApps = false
        config.scratchpads["edge"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 70)
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let editorB = TestWindow.new(id: 1, parent: workspaceB.rootTilingContainer, app: .other)
        let parkedTile = TestWindow.new(id: 2, parent: workspaceA.floatingWindowsContainer, app: .shared)
        let floatingSibling = TestWindow.new(id: 3, parent: workspaceA.floatingWindowsContainer, app: .shared)
        _ = parkedTile.focusWindow()
        _ = await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)

        // Park both windows in A's hidden-apps container while on B
        _ = editorB.focusWindow()
        TestApp.shared.isAppHidden = true
        markTiledPopupHiddenForInvisibleWorkspace(pid: TestApp.shared.pid)
        try await syncWindowsOfApp(pid: TestApp.shared.pid, isHidden: true)
        #expect(parkedTile.parent is MacosHiddenAppsWindowsContainer)
        #expect(floatingSibling.parent is MacosHiddenAppsWindowsContainer)

        // Simulate reactivation race: macOS has already reported isAppHidden = false before syncWindowsOfApp catches up
        TestApp.shared.isAppHidden = false
        let result = await parseCommand("move-node-to-workspace --window-id \(floatingSibling.windowId) c").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        let workspaceC = Workspace.get(byName: "c")
        #expect(parkedTile.parent is MacosHiddenAppsWindowsContainer)
        assertEquals(parkedTile.nodeWorkspace, workspaceC)
        #expect(isTemporarilyTiledPopup(parkedTile.windowId))
        assertEquals(parkedTile.layoutReason, .macos(prevParentKind: .tilingContainer))

        // When syncWindowsOfApp(isHidden: false) catches up, parkedTile returns tiled on workspace C
        try await syncWindowsOfApp(pid: TestApp.shared.pid, isHidden: false)
        #expect(parkedTile.parent is TilingContainer)
        assertEquals(parkedTile.nodeWorkspace, workspaceC)
        #expect(floatingSibling.isFloating)
        assertEquals(floatingSibling.nodeWorkspace, workspaceC)
    }
}
