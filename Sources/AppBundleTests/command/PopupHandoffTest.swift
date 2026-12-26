@testable import AppBundle
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct PopupHandoffTest {
    let first: TestWindow
    let second: TestWindow
    let editor: TestWindow

    init() {
        setUpWorkspacesForTests()
        updateFocusCache(nil)
        let workspace = Workspace.get(byName: "a")
        for app in [TestApp.shared, TestApp.other] {
            let id = app.rawAppBundleId.orDie()
            config.scratchpads[id] = Scratchpad(appId: id, widthPercent: 70, heightPercent: 80)
        }
        first = TestWindow.new(id: 1, parent: workspace.floatingWindowsContainer, app: .shared)
        second = TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer, app: .other)
        editor = TestWindow.new(id: 3, parent: workspace.rootTilingContainer, app: .fallback)
        _ = first.focusWindow()
    }

    private func switchTo(_ target: Window, at now: ContinuousClock.Instant) {
        let previous = globalFocus.windowOrNil
        PopupHandoff.newRequest()
        target.app.unhideApp()
        _ = target.focusWindow()
        PopupHandoff.begin(from: previous, to: target, now: now)
    }

    @Test func alternatingShortcutsSurviveFallbackAfterTargetActivation() {
        defer { PopupHandoff.newRequest() }
        for i in 0 ..< 24 {
            let (from, to) = i.isMultiple(of: 2) ? (first, second) : (second, first)
            let start = ContinuousClock.now
            switchTo(to, at: start)
            #expect(appForTests?.pid == to.app.pid)
            // A layout finishing early must not hide the active app or dispatch another activation.
            let layout = PendingNativeFocus(focusBefore: from, focusAfter: to)
            appForTests = from.app
            layout.focusIfPending()
            #expect(appForTests?.pid == from.app.pid)
            updateFocusCache(from, now: start + .milliseconds(3))
            #expect(globalFocus.windowOrNil === to)

            // Both orders occur: NSWorkspace can confirm activation before AX or vice versa.
            appForTests = to.app
            if i.isMultiple(of: 2) {
                #expect(!PopupHandoff.ignoresActivation(to.app.pid, isPopup: true, now: start + .milliseconds(6)))
            }
            updateFocusCache(to, now: start + .milliseconds(8))
            from.app.hideApp()
            updateFocusCache(from, now: start + .milliseconds(10)) // Late reply from the outgoing app
            #expect(isKnownNativeFocused(to))

            // macOS finishes hiding the old app and switches to the editor 16–24 ms after activation.
            appForTests = editor.app
            let fallback = start + .milliseconds(i.isMultiple(of: 2) ? 22 : 30)
            #expect(PopupHandoff.ignoresActivation(editor.app.pid, isPopup: false, now: fallback, hadInput: false))
            #expect(appForTests?.pid == to.app.pid)
            updateFocusCache(editor, now: fallback + .milliseconds(10))
            #expect(globalFocus.windowOrNil === to)
            #expect(!to.isHiddenPopup)
            updateFocusCache(to, now: fallback + .milliseconds(15))
            #expect(shouldDismissPopupOnShortcut(app: to.app, frontmostPid: to.app.pid))
        }
    }

    @Test func genuineSwitchWinsEvenDuringTheHide() {
        let now = ContinuousClock.now
        switchTo(second, at: now)
        updateFocusCache(second, now: now + .milliseconds(8))
        appForTests = editor.app
        #expect(!PopupHandoff.ignoresActivation(editor.app.pid, isPopup: false, now: now + .milliseconds(16), hadInput: true))
        updateFocusCache(editor, now: now + .milliseconds(20))
        #expect(globalFocus.windowOrNil === editor)
        #expect(appForTests?.pid == editor.app.pid)
    }

    @Test func retryIsOneShotAndDuplicatesDoNotExtendItsDeadline() {
        let now = ContinuousClock.now
        switchTo(second, at: now)
        updateFocusCache(second, now: now + .milliseconds(5))
        let pid = editor.app.pid
        #expect(PopupHandoff.ignoresActivation(pid, isPopup: false, now: now + .milliseconds(21), hadInput: false))
        appForTests = editor.app
        #expect(PopupHandoff.ignoresActivation(pid, isPopup: false, now: now + .milliseconds(30), hadInput: false))
        #expect(appForTests?.pid == pid)
        #expect(!PopupHandoff.ignoresActivation(pid, isPopup: false, now: now + .milliseconds(310), hadInput: false))
        updateFocusCache(editor, now: now + .milliseconds(320))
        #expect(globalFocus.windowOrNil === editor)
    }

    @Test func expiredAndUnrelatedActivationsAreNotReclaimed() {
        let now = ContinuousClock.now
        switchTo(second, at: now)
        updateFocusCache(second, now: now + .milliseconds(5))
        updateFocusCache(second, now: now + .milliseconds(85))
        #expect(!PopupHandoff.ignoresActivation(editor.app.pid, isPopup: false, now: now + .milliseconds(105), hadInput: false))
        switchTo(first, at: now)
        updateFocusCache(first, now: now + .milliseconds(10))
        #expect(!PopupHandoff.ignoresActivation(999, isPopup: true, now: now + .milliseconds(25), hadInput: false))
    }

    @Test func reversalBeforeActivationAndDelayedHide() {
        let now = ContinuousClock.now
        switchTo(second, at: now)
        let old = PopupHandoff.latestRequest
        switchTo(first, at: now + .milliseconds(5))
        #expect(old != PopupHandoff.latestRequest)
        updateFocusCache(second, now: now + .milliseconds(8))
        #expect(globalFocus.windowOrNil === first)
        #expect(PopupHandoff.supersedesVisibilityChange(of: first.app.pid, hidden: true, hadInput: false))
        #expect(!PopupHandoff.supersedesVisibilityChange(of: first.app.pid, hidden: true, hadInput: true))
        #expect(!PopupHandoff.supersedesVisibilityChange(of: second.app.pid, hidden: true, hadInput: false))
        #expect(PopupHandoff.supersedesVisibilityChange(of: second.app.pid, hidden: false, hadInput: false))
        #expect(!PopupHandoff.supersedesVisibilityChange(of: second.app.pid, hidden: false, hadInput: true))
        PopupHandoff.newRequest() // Explicit dismissal
        #expect(!PopupHandoff.supersedesVisibilityChange(of: first.app.pid, hidden: true, hadInput: false))
    }

    @Test func workspaceChangeAndWindowDestructionCancelRecovery() {
        let now = ContinuousClock.now
        switchTo(second, at: now)
        updateFocusCache(second, now: now)
        _ = Workspace.get(byName: "b").focusWorkspace()
        #expect(!PopupHandoff.ignoresActivation(editor.app.pid, isPopup: false, now: now + .milliseconds(30), hadInput: false))
        _ = first.focusWindow()
        switchTo(second, at: now)
        updateFocusCache(second, now: now)
        second.unbindFromParent()
        #expect(!PopupHandoff.ignoresActivation(editor.app.pid, isPopup: false, now: now + .milliseconds(30), hadInput: false))
    }

    @Test func noHandoffFromKeptOpenPopupOrOrdinaryWindow() async {
        await parseCommand("keep-live on").cmdOrDie.run(.defaultEnv, .emptyStdin)
        #expect(first.isKeptLive)
        switchTo(second, at: .now)
        #expect(!PopupHandoff.isTarget(second))
        _ = editor.focusWindow()
        switchTo(second, at: .now)
        #expect(!PopupHandoff.isTarget(second))
    }

    @Test func newerSwitchSupersedesTheOldFocusReplyAndCommand() async throws {
        let popup = parseCommand("scratchpad chat").cmdOrDie
        let browser = parseCommand("focus-app example.browser").cmdOrDie
        let workspace = parseCommand("workspace 2").cmdOrDie
        let staleApp = TestApp.fallback
        staleApp.focusedWindow = editor
        appForTests = staleApp
        defer {
            staleApp.beforeFocusReply = nil
            appForTests = nil
        }
        for (older, newer) in [(popup, browser), (browser, popup), (browser, workspace), (popup, popup)] {
            var log: [String] = []
            let pending = try #require(AppSwitchShortcut.register(older, bindingId: 9) { log.append($0) })
            staleApp.beforeFocusReply = { _ = AppSwitchShortcut.register(newer) }
            await #expect(throws: CancellationError.self) {
                try await runLightSession(.hotkeyBinding, .forceRun, appSwitch: pending) {
                    Issue.record("Executed a superseded app switch")
                }
            }
            #expect(globalFocus.windowOrNil === first)
            #expect(!isKnownNativeFocused(editor))
            #expect(log.count == 2)
            #expect(log.last?.contains("stage: focusQuery") == true)
            #expect(log.last?.contains("superseded by") == true)
        }
    }

    @Test func receiptPrecedesDispatchAndSurvivesImmediateSupersession() async throws {
        var log: [String] = []
        let one = parseCommand("scratchpad private-target").cmdOrDie
        let two = parseCommand("scratchpad other-target").cmdOrDie
        let pending = try #require(AppSwitchShortcut.register(one, bindingId: 8) { log.append($0) })
        #expect(log.count == 1)
        #expect(log.first?.contains("received scratchpad (binding 8)") == true)
        let newer = try #require(AppSwitchShortcut.register(two, bindingId: 9) { log.append($0) })
        await #expect(throws: CancellationError.self) {
            try await runLightSession(.hotkeyBinding, .forceRun, appSwitch: pending) {
                Issue.record("A superseded shortcut reached its command")
            }
        }
        pending.finish(.cancelled) // The outer session also saw the cancellation.
        try newer.checkCurrent()
        #expect(log.count == 3)
        #expect(log.last?.contains("superseded by scratchpad (stage: dispatch") == true)
        let ids = log.map { $0.prefix { $0 != ":" } }
        #expect(ids.first == ids.last)
        #expect(Set(ids).count == 2)
        #expect(!log.joined().contains("target"))
    }

    @Test func popupSupersessionIsNotReportedAsSuccessfulShellCompletion() throws {
        let cmd = parseCommand("scratchpad private-target").cmdOrDie
        for stage in [AppSwitchShortcut.Stage.appLookup, .unhide, .popupPlacement] {
            var log: [String] = []
            let pending = try #require(AppSwitchShortcut.register(cmd) { log.append($0) })
            let request = PopupHandoff.newRequest()
            #expect(PopupHandoff.isCurrent(request, shortcut: pending, at: stage))
            pending.expectActivation(second.app.pid, action: .show)
            PopupHandoff.newRequest()
            #expect(!PopupHandoff.isCurrent(request, shortcut: pending, at: stage))
            pending.finish(.completed)
            AppSwitchShortcut.observedActivation(second.app.pid)
            #expect(log.count == 2)
            #expect(log.last?.contains("superseded (stage: \(stage.rawValue), action: show") == true)
        }
    }

    @Test func failedAndRemovedCommandsGetOneOutcomeWithoutArgumentsOrErrors() async throws {
        let missing = parseCommand("scratchpad private-target").cmdOrDie
        for removed in [true, false] {
            var log: [String] = []
            let press = try #require(AppSwitchShortcut.register(missing, bindingId: 7) { log.append($0) })
            await press.runCommand(removed ? nil : missing)
            press.finish(.completed)
            #expect(log.count == (removed ? 2 : 3))
            #expect(log.last?.contains(removed ? "bindingRemoved" : "failed (stage: command") == true)
            #expect(log.contains { $0.contains("command started") } == !removed)
            #expect(!log.joined().contains("private-target"))
            #expect(!log.joined().contains("Unknown scratchpad"))
            #expect(CmdEnv(appSwitch: press).asMap.isEmpty)
        }
    }

    @Test func onlyTheLatestMatchingActivationIsRecordedOnceAndWithinOneSecond() throws {
        let cmd = parseCommand("focus-app example.private").cmdOrDie
        var log: [String] = []
        let old = try #require(AppSwitchShortcut.register(cmd) { log.append($0) })
        old.expectActivation(first.app.pid, action: .focus)
        let press = try #require(AppSwitchShortcut.register(cmd) { log.append($0) })
        press.expectActivation(second.app.pid, action: .focus)
        press.finish(.completed) // AppKit often notifies after the session exits.
        AppSwitchShortcut.observedActivation(first.app.pid)
        AppSwitchShortcut.observedActivation(second.app.pid)
        AppSwitchShortcut.observedActivation(second.app.pid)
        let expired = try #require(AppSwitchShortcut.register(cmd) { log.append($0) })
        expired.expectActivation(first.app.pid, action: .focus)
        AppSwitchShortcut.observedActivation(first.app.pid, now: .now + .seconds(2))
        #expect(log.filter { $0.contains("activation observed") }.count == 1)
        #expect(!log.joined().contains("example.private"))
    }

    @Test func relativeActionsKeepEveryPress() throws {
        let current = try #require(AppSwitchShortcut.register(parseCommand("focus-app example.editor").cmdOrDie))
        for _ in 0 ..< 3 {
            #expect(AppSwitchShortcut.register(parseCommand("resize smart +50").cmdOrDie) == nil)
            try current.checkCurrent()
        }
        #expect(AppSwitchShortcut.register(parseCommand("focus left").cmdOrDie) == nil)
        #expect(throws: CancellationError.self) { try current.checkCurrent() }
    }
}
