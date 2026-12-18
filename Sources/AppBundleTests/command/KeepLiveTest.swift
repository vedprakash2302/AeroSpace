@testable import AppBundle
import Common
import CoreGraphics
import Testing

@MainActor
@Suite(.serializedGlobally)
struct KeepLiveTest {
    init() {
        setUpWorkspacesForTests()
        forgetStalePopupWindows()
    }

    // MARK: - Command parsing & execution

    @Test func testParseCommand() {
        #expect(parseCommand("keep-live").errorOrNil == nil)
        #expect(parseCommand("keep-live on").errorOrNil == nil)
        #expect(parseCommand("keep-live off").errorOrNil == nil)
        #expect(parseCommand("keep-live on --fail-if-noop").errorOrNil == nil)
        #expect(parseCommand("keep-live off --fail-if-noop").errorOrNil == nil)
        #expect(parseCommand("keep-live --window-id 42").errorOrNil == nil)
        #expect(parseCommand("keep-live --fail-if-noop").errorOrNil == "--fail-if-noop requires 'on' or 'off' argument")
    }

    @Test func testKeepLivePreservesTiledFloatingAndPinnedLayouts() async {
        let workspace = Workspace.get(byName: name)
        let tiled = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        let floating = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer)
        let pinned = TestWindow.new(id: 3, parent: workspace.floatingWindowsContainer)
        pinned.isSticky = true

        // Tiled window stays tiled and on the same workspace
        assertEquals(tiled.focusWindow(), true)
        await parseCommand("keep-live on").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(tiled.isKeptLive)
        #expect(tiled.isManuallyKeptLive)
        #expect(tiled.parent is TilingContainer)
        #expect(!tiled.isFloating)
        #expect(!tiled.isSticky)
        assertEquals(tiled.nodeWorkspace, workspace)

        // Toggle off returns to normal without changing layout
        await parseCommand("keep-live").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(!tiled.isKeptLive)
        #expect(tiled.parent is TilingContainer)

        // Floating window stays floating
        assertEquals(floating.focusWindow(), true)
        await parseCommand("keep-live").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(floating.isKeptLive)
        #expect(floating.isFloating)
        #expect(!floating.isSticky)

        // Pinned window stays pinned
        assertEquals(pinned.focusWindow(), true)
        await parseCommand("keep-live on").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(pinned.isKeptLive)
        #expect(pinned.isSticky)
        #expect(pinned.isFloating)
    }

    @Test func testFailIfNoop() async {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        assertEquals(window.focusWindow(), true)

        let offWhenOff = await parseCommand("keep-live off --fail-if-noop").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(offWhenOff.exitCode.rawValue, EXIT_CODE_TWO)

        let onFirst = await parseCommand("keep-live on --fail-if-noop").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(onFirst.exitCode.rawValue, EXIT_CODE_ZERO)
        #expect(window.isKeptLive)

        let onAgain = await parseCommand("keep-live on --fail-if-noop").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(onAgain.exitCode.rawValue, EXIT_CODE_TWO)

        let offFirst = await parseCommand("keep-live off --fail-if-noop").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(offFirst.exitCode.rawValue, EXIT_CODE_ZERO)
        #expect(!window.isKeptLive)
    }

    @Test func testKeepLiveOnMinimizedWindowFails() async {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        enterMacOsNativeUnconventionalState(window: window, container: macosMinimizedWindowsContainer, adaptiveWeight: 1)

        let res = await parseCommand("keep-live on --window-id 1").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(res.exitCode.rawValue, EXIT_CODE_TWO)
        #expect(!window.isKeptLive)
    }

    // MARK: - Invisible workspace action

    @Test func testActionForWindowOnInvisibleWorkspaceSkipsKeptLive() {
        // Normal tiled/floating window kept live: never corner-hidden
        assertEquals(
            actionForWindowOnInvisibleWorkspace(
                isInHiddenAppsContainer: false,
                isAppHidden: false,
                isScratchpad: false,
                isFocusedApp: false,
                isKeptLive: true,
            ),
            .skip,
        )
        // Pop-up window kept live: never app-hidden and never corner-hidden
        assertEquals(
            actionForWindowOnInvisibleWorkspace(
                isInHiddenAppsContainer: false,
                isAppHidden: false,
                isScratchpad: true,
                isFocusedApp: false,
                isPopupKeptOpen: true,
                isKeptLive: true,
            ),
            .skip,
        )
        // Non-kept-live sibling of a kept-live pop-up app: tucked to corner without hiding the shared app
        assertEquals(
            actionForWindowOnInvisibleWorkspace(
                isInHiddenAppsContainer: false,
                isAppHidden: false,
                isScratchpad: true,
                isFocusedApp: false,
                isPopupKeptOpen: true,
                isKeptLive: false,
            ),
            .hideInCorner,
        )
    }

    // MARK: - Pop-up Keep Live integration

    @Test func testKeptLivePopupStaysOpenAcrossAppsAndWorkspacesWithoutChangingMode() async {
        config.scratchpads["notes"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 80)
        let wsA = Workspace.get(byName: "a")
        let wsB = Workspace.get(byName: "b")
        let popup = TestWindow.new(id: 1, parent: wsA.floatingWindowsContainer, app: .shared)
        let other = TestWindow.new(id: 2, parent: wsB.rootTilingContainer, app: .other)
        assertEquals(popup.focusWindow(), true)

        await parseCommand("keep-live on").cmdOrDie.run(.defaultEnv, .emptyStdin)

        #expect(popup.isKeptLive)
        #expect(!popup.isSticky)
        #expect(popup.isFloating)
        #expect(!popup.isTiledPopup)
        #expect(popup.isKeptOpenPopup)
        #expect(popup.isKeptOpenPopupRightNow)
        #expect(TestApp.shared.isPopupKeptOpen)
        #expect(TestApp.shared.isPopupKeptOpenOnAnyWorkspace)
        #expect(keptOpenPopupPidsRightNow().contains(TestApp.shared.pid))
        assertEquals(focusedKeptOpenPopupKind(of: TestApp.shared), .keptLive(isAutoDetectedOnly: false))
        #expect(!shouldDismissPopupOnShortcut(app: TestApp.shared))
        #expect(shouldFocusPopupWindowInPlace(popup))
        assertEquals(selectKeptOpenPopupWindow(from: [popup]), popup)

        // Switching to another app on another workspace keeps the pop-up live and unhidden on wsA
        assertEquals(other.focusWindow(), true)
        #expect(popup.nodeWorkspace === wsA)
        #expect(popup.isKeptOpenPopupRightNow)
        #expect(keptOpenPopupPidsRightNow().contains(TestApp.shared.pid))
        hidePopupAppIfInactive(TestApp.shared, reason: "switched to other app")
        #expect(!TestApp.shared.isAppHidden)

        // Turning Keep Live off while another app is focused immediately hides the pop-up
        stopKeepingWindowLive(windowId: popup.windowId, frontmostPid: TestApp.other.pid)
        #expect(!popup.isKeptLive)
        #expect(!keptOpenPopupPidsRightNow().contains(TestApp.shared.pid))
        #expect(TestApp.shared.isAppHidden)
    }

    @Test func testKeptLivePopupSiblingIsNotDisturbedWhenSummoningOtherSibling() async {
        config.scratchpads["notes"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 80)
        let wsA = Workspace.get(byName: "a")
        let wsB = Workspace.get(byName: "b")
        let sharedPopup = TestWindow.new(id: 1, parent: wsA.floatingWindowsContainer, app: .shared)
        let siblingPopup = TestWindow.new(id: 2, parent: wsA.floatingWindowsContainer, app: .shared)
        let other = TestWindow.new(id: 3, parent: wsB.rootTilingContainer, app: .other)

        assertEquals(sharedPopup.focusWindow(), true)
        await parseCommand("keep-live on").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(other.focusWindow(), true)

        // Summoning the non-kept-live sibling onto wsB must leave sharedPopup untouched on wsA
        summonScratchpadWindow(siblingPopup, config.scratchpads["notes"]!, to: wsB)
        assertEquals(siblingPopup.nodeWorkspace, wsB)
        assertEquals(sharedPopup.nodeWorkspace, wsA)
        #expect(sharedPopup.isKeptLive)

        // Native focus on sharedPopup must NOT summon/move it off wsA
        onNativeFocusChangedForScratchpads(from: other, to: sharedPopup)
        assertEquals(sharedPopup.nodeWorkspace, wsA)
    }

    @Test func testNativeHideClearsManualKeepLiveAndSuppressesAutoDetect() async {
        config.scratchpads["notes"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 80)
        let wsA = Workspace.get(byName: "a")
        let popup = TestWindow.new(id: 1, parent: wsA.floatingWindowsContainer, app: .shared)
        let other = TestWindow.new(id: 2, parent: wsA.rootTilingContainer, app: .other)
        assertEquals(popup.focusWindow(), true)

        await parseCommand("keep-live on").cmdOrDie.run(.defaultEnv, .emptyStdin)
        applyAutoDetectedSharedWindows(detectedWindowIds: [popup.windowId], onScreenWindowIds: [popup.windowId, other.windowId])
        #expect(popup.isKeptLive)

        // Explicit Cmd-H clears manual Keep Live and suppresses the active auto-detect
        handleNativePopupHide(pid: TestApp.shared.pid, focusedWorkspace: wsA, wasAlreadyHiddenByAeroSpace: false)
        #expect(!popup.isManuallyKeptLive)
        #expect(!popup.isAutoDetectedShared)
        #expect(!popup.isKeptLive)
    }

    @Test func testClosingKeptLivePopupHidesRemainingInactiveSibling() async {
        config.scratchpads["notes"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 80)
        let wsA = Workspace.get(byName: "a")
        let sharedPopup = TestWindow.new(id: 1, parent: wsA.floatingWindowsContainer, app: .shared)
        let siblingPopup = TestWindow.new(id: 2, parent: wsA.floatingWindowsContainer, app: .shared)
        let other = TestWindow.new(id: 3, parent: wsA.rootTilingContainer, app: .other)

        assertEquals(sharedPopup.focusWindow(), true)
        await parseCommand("keep-live on").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(other.focusWindow(), true)

        let wasKeptOpen = sharedPopup.isKeptOpenPopup
        sharedPopup.lifeStatus = .dead
        sharedPopup.unbindFromParent()
        recheckPopupKeepOpenAfterWindowRemoved(windowId: sharedPopup.windowId, app: TestApp.shared, wasKeptOpenPopup: wasKeptOpen)

        #expect(!sharedPopup.isKeptLive)
        #expect(!siblingPopup.isKeptLive)
        #expect(TestApp.shared.isAppHidden)
    }

    // MARK: - Manual vs auto-detect & suppression state machine

    @Test func testAutoDetectSuppressionAndAutoResetWhenShareStops() async {
        let ws = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: ws.rootTilingContainer)
        assertEquals(window.focusWindow(), true)

        // 1. Auto-detect turns Keep Live on
        let changed1 = applyAutoDetectedSharedWindows(detectedWindowIds: [window.windowId], onScreenWindowIds: [window.windowId])
        #expect(changed1)
        #expect(window.isAutoDetectedShared)
        #expect(!window.isManuallyKeptLive)
        #expect(window.isKeptLive)

        // 2. User toggles Keep Live off -> suppresses auto-detect while share continues
        await parseCommand("keep-live").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(!window.isKeptLive)
        #expect(!window.isAutoDetectedShared)

        // Refreshing while Teams border is still active keeps it suppressed
        let changedWhileSuppressed = applyAutoDetectedSharedWindows(detectedWindowIds: [window.windowId], onScreenWindowIds: [window.windowId])
        #expect(!changedWhileSuppressed)
        #expect(!window.isKeptLive)

        // 3. Share ends while window is still on-screen -> clears suppression
        _ = applyAutoDetectedSharedWindows(detectedWindowIds: [], onScreenWindowIds: [window.windowId])
        #expect(!window.isKeptLive)

        // 4. Next meeting starts sharing the same window -> auto-detect works fresh again!
        let changedNextShare = applyAutoDetectedSharedWindows(detectedWindowIds: [window.windowId], onScreenWindowIds: [window.windowId])
        #expect(changedNextShare)
        #expect(window.isAutoDetectedShared)
        #expect(window.isKeptLive)
    }

    @Test func testManualKeepLiveSurvivesAutoDetectStopping() async {
        let ws = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: ws.rootTilingContainer)
        assertEquals(window.focusWindow(), true)

        await parseCommand("keep-live on").cmdOrDie.run(.defaultEnv, .emptyStdin)
        applyAutoDetectedSharedWindows(detectedWindowIds: [window.windowId], onScreenWindowIds: [window.windowId])
        #expect(window.isManuallyKeptLive)
        #expect(window.isAutoDetectedShared)

        // Sharing ends -> auto-detect clears, but explicit manual Keep Live stays on
        applyAutoDetectedSharedWindows(detectedWindowIds: [], onScreenWindowIds: [window.windowId])
        #expect(!window.isAutoDetectedShared)
        #expect(window.isManuallyKeptLive)
        #expect(window.isKeptLive)
    }

    @Test func testAutoDetectPreservedAcrossSpaceSwitchAndAutoHidesPopupWhenShareEnds() {
        config.scratchpads["notes"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 80)
        let ws = Workspace.get(byName: name)
        let popup = TestWindow.new(id: 1, parent: ws.floatingWindowsContainer, app: .shared)
        let other = TestWindow.new(id: 2, parent: ws.rootTilingContainer, app: .other)
        assertEquals(other.focusWindow(), true)

        // Auto-detected on Space 1
        applyAutoDetectedSharedWindows(detectedWindowIds: [popup.windowId], onScreenWindowIds: [popup.windowId, other.windowId], frontmostPid: TestApp.other.pid)
        #expect(popup.isKeptLive)
        #expect(!TestApp.shared.isAppHidden)

        // Swiped to another macOS Space: neither popup nor its sharing indicator is in onScreenWindowIds
        popup.lifeStatus = .invisible
        applyAutoDetectedSharedWindows(detectedWindowIds: [], onScreenWindowIds: [], frontmostPid: TestApp.other.pid)
        #expect(popup.isKeptLive)
        #expect(keptOpenPopupPidsRightNow().contains(TestApp.shared.pid))
        #expect(!TestApp.shared.isAppHidden)

        // Back on Space 1 and share ended: popup IS on-screen, indicator is GONE -> stops Keep Live and hides inactive pop-up
        popup.lifeStatus = .alive
        applyAutoDetectedSharedWindows(detectedWindowIds: [], onScreenWindowIds: [popup.windowId, other.windowId], frontmostPid: TestApp.other.pid)
        #expect(!popup.isKeptLive)
        #expect(TestApp.shared.isAppHidden)
    }

    // MARK: - TrayMenuModel separation between Live / Sharing and Kept Open

    @Test func testTrayMenuSeparatesKeptLiveFromKeptOpenPopups() async {
        config.scratchpads["notes"] = Scratchpad(appId: TestApp.shared.rawAppBundleId!, widthPercent: 70, heightPercent: 80)
        let ws = Workspace.get(byName: name)
        let popup = TestWindow.new(id: 1, parent: ws.floatingWindowsContainer, app: .shared)
        let tiled = TestWindow.new(id: 2, parent: ws.rootTilingContainer, app: .other)
        assertEquals(popup.focusWindow(), true)

        // Pop-up kept live only (not pinned, not tiled): appears under keptLiveWindows, NOT keptOpenPopups
        await parseCommand("keep-live on").cmdOrDie.run(.defaultEnv, .emptyStdin)
        applyAutoDetectedSharedWindows(detectedWindowIds: [tiled.windowId], onScreenWindowIds: [popup.windowId, tiled.windowId])
        updateTrayText()

        assertEquals(TrayMenuModel.shared.keptOpenPopups, [])
        assertEquals(TrayMenuModel.shared.keptLiveWindows.count, 2)
        let popupEntry = TrayMenuModel.shared.keptLiveWindows.first { $0.windowId == popup.windowId }
        let tiledEntry = TrayMenuModel.shared.keptLiveWindows.first { $0.windowId == tiled.windowId }
        assertEquals(popupEntry?.isManual, true)
        assertEquals(popupEntry?.isAutoDetected, false)
        assertEquals(tiledEntry?.isManual, false)
        assertEquals(tiledEntry?.isAutoDetected, true)

        // Temporarily tiling the pop-up puts it into keptOpenPopups (Tiled Pop-ups) as well
        await parseCommand("layout floating tiling").cmdOrDie.run(.defaultEnv, .emptyStdin)
        updateTrayText()
        assertEquals(TrayMenuModel.shared.keptOpenPopups.count, 1)
        assertEquals(TrayMenuModel.shared.keptOpenPopups.first?.workspaceName, ws.name)
    }

    // MARK: - Empirical WindowServer auto-detection signals

    @Test func testDetectLiveTeamsMacOs27Capture() {
        // Exact empirical snapshot from macOS 27.3 + Microsoft Teams window sharing of Hermes Agent (id=7709, pid=97035)
        let windows: [CgWindowSnapshot] = [
            CgWindowSnapshot(windowId: 8476, pid: 97055, ownerName: "ThemeWidgetControlViewService", name: "", layer: 0, isOnScreen: false, alpha: 1.0, bounds: Rect(topLeftX: 110, topLeftY: 39, width: 66, height: 20)),
            CgWindowSnapshot(windowId: 8475, pid: 97035, ownerName: "Hermes Agent", name: "Window", layer: 0, isOnScreen: true, alpha: 1.0, bounds: Rect(topLeftX: 110, topLeftY: 39, width: 66, height: 20)),
            CgWindowSnapshot(windowId: 8473, pid: 9982, ownerName: "Microsoft Teams", name: "Sharing control bar", layer: 19, isOnScreen: true, alpha: 1.0, bounds: Rect(topLeftX: 716, topLeftY: 33, width: 297, height: 35)),
            CgWindowSnapshot(windowId: 8471, pid: 10006, ownerName: "Microsoft Teams ModuleHost", name: "Sharing Indicator", layer: 0, isOnScreen: true, alpha: 1.0, bounds: Rect(topLeftX: 104, topLeftY: 33, width: 1521, height: 954)),
            CgWindowSnapshot(windowId: 7709, pid: 97035, ownerName: "Hermes Agent", name: "Hermes Agent", layer: 0, isOnScreen: true, alpha: 1.0, bounds: Rect(topLeftX: 104, topLeftY: 33, width: 1521, height: 954)),
            CgWindowSnapshot(windowId: 6390, pid: 80001, ownerName: "Cody", name: "Cody", layer: 0, isOnScreen: true, alpha: 1.0, bounds: Rect(topLeftX: 28, topLeftY: 49, width: 1672, height: 1039)),
        ]
        let managed: Set<CGWindowID> = [7709, 6390]

        #expect(hasPotentialSharingPillCandidate(in: windows.filter(\.isOnScreen), managedNativeWindowIds: managed))
        assertEquals(detectSharedNativeWindowIds(from: windows, managedNativeWindowIds: managed), [7709])
    }

    @Test func testDetectTeamsRedBorderAloneAndAccordionZOrder() {
        // Two managed windows at identical bounds (accordion stack); Teams red border sits right above window 200
        let frame = Rect(topLeftX: 100, topLeftY: 40, width: 1400, height: 900)
        let windows: [CgWindowSnapshot] = [
            CgWindowSnapshot(windowId: 100, pid: 10, ownerName: "Safari", name: "Front", layer: 0, isOnScreen: true, alpha: 1.0, bounds: frame),
            CgWindowSnapshot(windowId: 900, pid: 99, ownerName: "Microsoft Teams ModuleHost", name: "Sharing Indicator", layer: 0, isOnScreen: true, alpha: 1.0, bounds: frame),
            CgWindowSnapshot(windowId: 200, pid: 20, ownerName: "Ghostty", name: "Shared Terminal", layer: 0, isOnScreen: true, alpha: 1.0, bounds: frame),
            CgWindowSnapshot(windowId: 300, pid: 30, ownerName: "Xcode", name: "Behind", layer: 0, isOnScreen: true, alpha: 1.0, bounds: frame),
        ]
        assertEquals(detectSharedNativeWindowIds(from: windows, managedNativeWindowIds: [100, 200, 300]), [200])
    }

    @Test func testDetectMacOsSharingPillAloneWithMultipleSamePidWindows() {
        // Universal macOS sharing pill without Teams (e.g. Zoom / Meet / Browser) on an app with two windows
        let windows: [CgWindowSnapshot] = [
            CgWindowSnapshot(windowId: 5001, pid: 99999, ownerName: "ThemeWidgetControlViewService", name: "", layer: 0, isOnScreen: false, alpha: 1.0, bounds: Rect(topLeftX: 806, topLeftY: 56, width: 66, height: 20)),
            CgWindowSnapshot(windowId: 5002, pid: 42, ownerName: "Safari", name: "Window", layer: 0, isOnScreen: true, alpha: 1.0, bounds: Rect(topLeftX: 806, topLeftY: 56, width: 66, height: 20)),
            CgWindowSnapshot(windowId: 101, pid: 42, ownerName: "Safari", name: "Window A", layer: 0, isOnScreen: true, alpha: 1.0, bounds: Rect(topLeftX: 50, topLeftY: 50, width: 700, height: 800)),
            CgWindowSnapshot(windowId: 102, pid: 42, ownerName: "Safari", name: "Window B (Shared)", layer: 0, isOnScreen: true, alpha: 1.0, bounds: Rect(topLeftX: 800, topLeftY: 50, width: 700, height: 800)),
        ]
        let managed: Set<CGWindowID> = [101, 102]

        #expect(hasPotentialSharingPillCandidate(in: windows.filter(\.isOnScreen), managedNativeWindowIds: managed))
        assertEquals(detectSharedNativeWindowIds(from: windows, managedNativeWindowIds: managed), [102])
    }

    @Test func testRejectsGreenButtonHoverPopoverAndNonSharingWindows() {
        // macOS green-button tiling hover popover uses ThemeWidgetControlViewService at a much larger size (~220x180)
        let windows: [CgWindowSnapshot] = [
            CgWindowSnapshot(windowId: 6001, pid: 99999, ownerName: "ThemeWidgetControlViewService", name: "", layer: 0, isOnScreen: false, alpha: 1.0, bounds: Rect(topLeftX: 110, topLeftY: 39, width: 220, height: 180)),
            CgWindowSnapshot(windowId: 6002, pid: 42, ownerName: "Safari", name: "Window", layer: 0, isOnScreen: true, alpha: 1.0, bounds: Rect(topLeftX: 110, topLeftY: 39, width: 220, height: 180)),
            // Off-screen or invisible Teams indicator must be ignored
            CgWindowSnapshot(windowId: 6003, pid: 99, ownerName: "Microsoft Teams ModuleHost", name: "Sharing Indicator", layer: 0, isOnScreen: false, alpha: 1.0, bounds: Rect(topLeftX: 104, topLeftY: 33, width: 1521, height: 954)),
            CgWindowSnapshot(windowId: 6004, pid: 99, ownerName: "Microsoft Teams ModuleHost", name: "Sharing Indicator", layer: 0, isOnScreen: true, alpha: 0.0, bounds: Rect(topLeftX: 104, topLeftY: 33, width: 1521, height: 954)),
            // Managed window
            CgWindowSnapshot(windowId: 101, pid: 42, ownerName: "Safari", name: "Safari", layer: 0, isOnScreen: true, alpha: 1.0, bounds: Rect(topLeftX: 104, topLeftY: 33, width: 1521, height: 954)),
        ]
        let managed: Set<CGWindowID> = [101]

        #expect(!hasPotentialSharingPillCandidate(in: windows.filter(\.isOnScreen), managedNativeWindowIds: managed))
        assertEquals(detectSharedNativeWindowIds(from: windows, managedNativeWindowIds: managed), [])
    }
}
