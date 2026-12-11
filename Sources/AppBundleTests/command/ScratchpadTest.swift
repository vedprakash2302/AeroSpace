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
                hasWindowOnVisibleWorkspace: false,
                isFocusedApp: false,
            ),
            .skip,
        )
        assertEquals(
            actionForWindowOnInvisibleWorkspace(
                isInHiddenAppsContainer: true,
                isAppHidden: false,
                isScratchpad: false,
                hasWindowOnVisibleWorkspace: false,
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
                hasWindowOnVisibleWorkspace: false,
                isFocusedApp: false,
            ),
            .hidePopupApp,
        )
        // Pop-up app with another window on a visible workspace must not have the whole app hidden
        assertEquals(
            actionForWindowOnInvisibleWorkspace(
                isInHiddenAppsContainer: false,
                isAppHidden: false,
                isScratchpad: true,
                hasWindowOnVisibleWorkspace: true,
                isFocusedApp: false,
            ),
            .hideInCorner,
        )
        // Normal window on an invisible workspace is corner-hidden
        assertEquals(
            actionForWindowOnInvisibleWorkspace(
                isInHiddenAppsContainer: false,
                isAppHidden: false,
                isScratchpad: false,
                hasWindowOnVisibleWorkspace: false,
                isFocusedApp: false,
            ),
            .hideInCorner,
        )
    }

    @Test func testBackgroundDetectedPopupIsHiddenUnlessJustLaunched() {
        #expect(shouldHideDetectedPopup(isStartup: false, isActive: false, wasJustLaunched: false))
        #expect(!shouldHideDetectedPopup(isStartup: false, isActive: true, wasJustLaunched: false))
        #expect(!shouldHideDetectedPopup(isStartup: false, isActive: false, wasJustLaunched: true))
        #expect(shouldHideDetectedPopup(isStartup: true, isActive: false, wasJustLaunched: true))

        let t0 = ContinuousClock.now
        markScratchpadAppLaunched("com.example.pad", now: t0)
        #expect(consumeRecentlyLaunchedScratchpadApp("com.example.pad", now: t0 + .seconds(2)))
        #expect(!consumeRecentlyLaunchedScratchpadApp("com.example.pad", now: t0 + .seconds(3))) // Consumed once

        markScratchpadAppLaunched("com.example.pad", now: t0)
        #expect(!consumeRecentlyLaunchedScratchpadApp("com.example.pad", now: t0 + .seconds(11))) // Expired
    }

    @Test func testFallbackFocusAfterHidingActivePopupOnEmptyWorkspaceIsIgnored() {
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let window1 = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer)
        let window2 = TestWindow.new(id: 2, parent: workspaceA.rootTilingContainer)
        _ = workspaceB.focusWorkspace() // Empty workspace B is focused
        assertEquals(globalFocus.workspace, workspaceB)

        let t0 = ContinuousClock.now
        suppressFallbackActivationAfterPopupHide(hiddenPids: [9999], expectedFocusWindowId: nil, now: t0)
        defer { clearSuppressedFallbackAfterPopupHide() }

        // macOS automatically activates window1 on workspace A when the active pop-up hides
        updateFocusCache(window1, now: t0 + .milliseconds(20))
        assertEquals(globalFocus.workspace, workspaceB)
        #expect(isKnownNativeFocused(window1))

        // Later explicit activation of another window works normally (one-shot was consumed)
        updateFocusCache(window2, now: t0 + .milliseconds(40))
        assertEquals(globalFocus.workspace, workspaceA)
        assertEquals(globalFocus.windowOrNil, window2)
    }

    @Test func testTransientInvisibleWorkspaceFallbackDuringWorkspaceSwitchIsIgnored() {
        let workspaceA = Workspace.get(byName: "a")
        let workspaceB = Workspace.get(byName: "b")
        let window1 = TestWindow.new(id: 1, parent: workspaceA.rootTilingContainer)
        let window2 = TestWindow.new(id: 2, parent: workspaceB.rootTilingContainer)
        _ = window2.focusWindow() // Workspace B is visible and focused, A is invisible
        assertEquals(globalFocus.workspace, workspaceB)

        let t0 = ContinuousClock.now
        suppressFallbackActivationAfterPopupHide(hiddenPids: [9999], expectedFocusWindowId: window2.windowId, now: t0)
        defer { clearSuppressedFallbackAfterPopupHide() }

        // Transient macOS fallback to window1 on invisible workspace A while window2's activation is in flight
        updateFocusCache(window1, now: t0 + .milliseconds(20))
        assertEquals(globalFocus.workspace, workspaceB)

        // Expected window2 activates and clears suppression
        updateFocusCache(window2, now: t0 + .milliseconds(40))
        assertEquals(globalFocus.workspace, workspaceB)
        assertEquals(globalFocus.windowOrNil, window2)

        // Subsequent explicit activation of window1 switches to workspace A
        updateFocusCache(window1, now: t0 + .milliseconds(60))
        assertEquals(globalFocus.workspace, workspaceA)
        assertEquals(globalFocus.windowOrNil, window1)
    }
}
