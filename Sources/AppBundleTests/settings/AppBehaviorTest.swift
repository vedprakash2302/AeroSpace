@testable import AppBundle
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct AppBehaviorTest {
    init() { setUpWorkspacesForTests() }

    private let cody = AppIdentity(appId: "com.sourcegraph.cody", name: "Cody")
    private let edge = AppIdentity(appId: "com.microsoft.edgemac", name: "Microsoft Edge")
    private let mail = AppIdentity(appId: "com.apple.mail", name: "Mail")
    private let mailspring = AppIdentity(appId: "com.mailspring.mailspring", name: "Mailspring")
    private let teams = AppIdentity(appId: "com.microsoft.teams2", name: "Microsoft Teams")
    private let zoom = AppIdentity(appId: "us.zoom.xos", name: "zoom.us")
    private let aside = AppIdentity(appId: "at.studio.AsideBrowser", name: "Aside")
    private let safari = AppIdentity(appId: "com.apple.Safari", name: "Safari")

    private var knownApps: [AppIdentity] { [cody, edge, mail, mailspring, teams, zoom, aside, safari] }

    /// Like the user's config: name rules, a call exception, a scratchpad and floating by default
    private func userDoc() -> ConfigDocument {
        var errors: [ConfigParseDiagnostic] = []
        let root = parseToml(
            """
            [scratchpad.aside]
            app-id = 'at.studio.AsideBrowser'

            [mode.main.binding]
            alt-s = 'scratchpad aside'

            [[on-window-detected]]
            if.app-name-regex-substring = 'Cody'
            run = 'move-node-to-workspace 1'

            [[on-window-detected]]
            if.app-name-regex-substring = 'Mail'
            run = 'move-node-to-workspace 3'

            [[on-window-detected]]
            if.app-id = 'us.zoom.xos'
            if.window-title-regex-substring = 'meeting'
            check-further-callbacks = true
            run = 'sticky on'

            [[on-window-detected]]
            if.app-name-regex-substring = 'Teams'
            run = ['layout floating', 'move-node-to-workspace 3']

            [[on-window-detected]]
            if.app-name-regex-substring = 'Edge'
            check-further-callbacks = true
            run = ['layout floating', 'move-node-to-workspace --focus-follows-window 2']

            [[on-window-detected]]
            if.app-name-regex-substring = 'Slack'
            run = 'move-node-to-workspace 3'

            [[on-window-detected]]
            if = 'test %{app-bundle-id} == com.example'
            run = 'layout tiling'

            [[on-window-detected]]
            check-further-callbacks = true
            run = 'layout floating'
            """,
            &errors,
        )
        assertEquals(errors, [])
        return ConfigDocument(root: root)
    }

    @Test func testBehaviorFollowsRuleOrder() {
        let doc = userDoc()
        // Cody's rule stops the checks, so the rule for every other app doesn't float it
        assertEquals(doc.behavior(of: cody).layout, .tile)
        assertEquals(doc.behavior(of: cody).hasOwnLayout, false)
        assertEquals(doc.behavior(of: cody).workspace, "1")
        #expect(doc.behavior(of: cody).isConfigured)

        assertEquals(doc.behavior(of: edge).layout, .float)
        assertEquals(doc.behavior(of: edge).workspace, "2")
        #expect(doc.behavior(of: edge).hasOwnLayout)

        let safari = doc.behavior(of: safari)
        assertEquals(safari.layout, .float)
        assertEquals(safari.hasOwnLayout, false)
        assertEquals(safari.workspace, nil)
        #expect(!safari.isConfigured)

        #expect(doc.behavior(of: zoom).callsFollow) // By default
        assertEquals(doc.behavior(of: aside).layout, .popup)
        #expect(doc.everyOtherAppFloats)
    }

    @Test func testConfiguredAppsAndOtherRules() {
        let doc = userDoc()
        let apps = doc.configuredApps(knownApps: knownApps).map(\.appId)
        assertEquals(Set(apps), Set([cody, mail, mailspring, zoom, teams, edge, aside].map(\.appId)))
        // Slack isn't known, and the command rule isn't about an app
        assertEquals(doc.otherRuleIndices(knownApps: knownApps), [5, 6])
    }

    @Test func testSharedNameRuleIsSplitOff() {
        var doc = userDoc()
        doc.setWorkspace("5", of: mail, knownApps: knownApps)
        assertEquals(doc.behavior(of: mail).workspace, "5")
        // Mailspring is matched by the 'Mail' rule too, and it's left as it was
        assertEquals(doc.behavior(of: mailspring).workspace, "3")
        assertEquals(doc.rules[1].appId, mail.appId)
        assertEquals(doc.rules[1].commands, ["move-node-to-workspace 5"])
        assertEquals(doc.rules[2].appNameRegexSubstring, "Mail")
    }

    @Test func testEditInPlaceKeepsConditionAndFlags() {
        var doc = userDoc()
        let before = doc.rules
        doc.setWorkspace("4", of: edge, knownApps: knownApps)
        assertEquals(doc.rules[4].appNameRegexSubstring, "Edge")
        assertEquals(doc.rules[4].commands, ["layout floating", "move-node-to-workspace --focus-follows-window 4"])
        // Other rules are untouched
        assertEquals(doc.rules.count, before.count)
        for index in before.indices where index != 4 { assertEquals(doc.rules[index], before[index]) }
    }

    @Test func testOwnLayoutWinsOverEveryOtherApp() {
        var doc = userDoc()
        // The rule with a command condition could match Edge windows too, so it isn't skipped
        var rules = doc.rules
        rules.remove(at: 6)
        doc.rules = rules
        doc.setLayout(.tile, of: edge, knownApps: knownApps)
        assertEquals(doc.behavior(of: edge).layout, .tile)
        #expect(doc.behavior(of: edge).hasOwnLayout)
        assertEquals(doc.rules[4].commands, ["layout tiling", "move-node-to-workspace --focus-follows-window 2"])
        assertEquals(doc.rules[4].checkFurtherCallbacks, false)
    }

    @Test func testNewAppRuleKeepsTheDefaultLayout() {
        var doc = userDoc()
        let original = doc
        doc.setWorkspace("2", of: safari, knownApps: knownApps)
        let index = doc.appRuleIndex(safari)
        assertEquals(index, doc.rules.count - 2) // Right before the rule for every other app
        #expect(doc.rules[index!].checkFurtherCallbacks)
        assertEquals(doc.behavior(of: safari).layout, .float)
        assertEquals(doc.behavior(of: safari).workspace, "2")

        doc.resetApp(safari, knownApps: knownApps)
        #expect(doc == original)
    }

    @Test func testCallsFollowTeamsAndZoomByDefault() {
        var doc = userDoc()
        let original = doc
        #expect(doc.behavior(of: teams).callsFollow)
        #expect(doc.behavior(of: zoom).callsFollow)
        #expect(!doc.behavior(of: safari).callsFollow)

        doc.setCallsFollow(false, of: teams)
        #expect(!doc.behavior(of: teams).callsFollow)
        assertEquals(doc.get(["extra-windows", "calls-follow-apps"]), .array([.string(zoom.appId)]))
        doc.setCallsFollow(true, of: teams)
        #expect(doc == original) // Back to the default, which isn't written down

        #expect(!doc.hasOwnSettings(safari, knownApps: knownApps))
        doc.setCallsFollow(true, of: safari)
        #expect(doc.behavior(of: safari).callsFollow)
        #expect(doc.hasOwnSettings(safari, knownApps: knownApps))
        doc.resetApp(safari, knownApps: knownApps)
        #expect(doc == original)
        doc.setCallsFollow(false, of: zoom)
        doc.resetApp(zoom, knownApps: knownApps)
        #expect(doc.behavior(of: zoom).callsFollow)
    }

    @Test func testOtherWindows() {
        var doc = userDoc()
        let original = doc
        #expect(!doc.behavior(of: edge).otherWindowsTile)
        doc.setOtherWindowsTile(true, of: edge)
        #expect(doc.behavior(of: edge).otherWindowsTile)
        assertEquals(doc.get(["extra-windows", "tile-apps"]), .array([.string(edge.appId)]))
        #expect(doc.hasOwnSettings(safari, knownApps: knownApps) == false)
        doc.setOtherWindowsTile(true, of: safari)
        #expect(doc.behavior(of: safari).isConfigured)
        #expect(doc.configuredApps(knownApps: knownApps).contains(safari))
        doc.resetApp(safari, knownApps: knownApps)
        doc.setOtherWindowsTile(false, of: edge)
        #expect(doc == original)
    }

    @Test func testPopup() {
        var doc = userDoc()
        doc.setLayout(.popup, of: teams, knownApps: knownApps)
        assertEquals(doc.behavior(of: teams).layout, .popup)
        let name = doc.scratchpadName(appId: teams.appId)
        assertEquals(name, "microsoft-teams")
        assertEquals(doc.setScratchpadKey(name!, "alt-s"), "⌥S is already used for: scratchpad aside")
        assertEquals(doc.setScratchpadKey(name!, "alt-t"), nil)
        assertEquals(doc.scratchpadKey(name!), "alt-t")

        doc.setLayout(.float, of: teams, knownApps: knownApps)
        assertEquals(doc.scratchpadName(appId: teams.appId), nil)
        assertEquals(doc.bindings(mode: mainModeId).map(\.key), ["alt-s", "alt-t"])
        assertEquals(doc.focusAppKey(for: teams), "alt-t") // Its shortcut switches to it now
        assertEquals(doc.behavior(of: teams).layout, .float)
        assertEquals(doc.behavior(of: teams).workspace, "3")
    }

    @Test func testAlwaysSticky() {
        var doc = userDoc()
        doc.setAlwaysSticky(true, of: cody, knownApps: knownApps)
        #expect(doc.behavior(of: cody).alwaysSticky)
        assertEquals(doc.behavior(of: cody).layout, .float) // Sticky windows float
        assertEquals(doc.rules[0].commands, ["move-node-to-workspace 1", "sticky on"])
        doc.setAlwaysSticky(false, of: cody, knownApps: knownApps)
        assertEquals(doc.rules[0].commands, ["move-node-to-workspace 1"])
    }

    @Test func testTilingEndsAlwaysSticky() {
        var doc = userDoc()
        doc.setAlwaysSticky(true, of: cody, knownApps: knownApps)
        doc.setLayout(.tile, of: cody, knownApps: knownApps)
        assertEquals(doc.behavior(of: cody).layout, .tile)
        #expect(!doc.behavior(of: cody).alwaysSticky)
    }

    @Test func testPlacementIsOneChoice() {
        var doc = userDoc()
        assertEquals(doc.behavior(of: cody).placement, .tile)

        doc.setPlacement(.pin, of: cody, knownApps: knownApps)
        assertEquals(doc.behavior(of: cody).placement, .pin)
        assertEquals(doc.behavior(of: cody).workspace, nil) // Pinned windows open where you are
        assertEquals(doc.rules[0].commands, ["layout floating", "sticky on"])

        doc.setPlacement(.float, of: cody, knownApps: knownApps) // Unpins
        assertEquals(doc.behavior(of: cody).placement, .float)
        assertEquals(doc.rules[0].commands, ["layout floating"])

        doc.setPlacement(.pin, of: cody, knownApps: knownApps)
        doc.setPlacement(.tile, of: cody, knownApps: knownApps)
        assertEquals(doc.behavior(of: cody).placement, .tile)
        assertEquals(doc.rules[0].commands, ["layout tiling"])

        doc.setPlacement(.popup, of: cody, knownApps: knownApps)
        assertEquals(doc.behavior(of: cody).placement, .popup)
        doc.setPlacement(.pin, of: cody, knownApps: knownApps)
        assertEquals(doc.behavior(of: cody).placement, .pin)
        assertEquals(doc.scratchpadName(appId: cody.appId), nil)
    }

    @Test func testFloatUnpinsAppOfSharedPinRule() {
        for checkFurther in [false, true] {
            var doc = parse(
                """
                [[on-window-detected]]
                if.app-name-regex-substring = 'Mail'
                check-further-callbacks = \(checkFurther)
                run = 'sticky on'
                """,
            )
            assertEquals(doc.behavior(of: mail).placement, .pin)

            doc.setPlacement(.float, of: mail, knownApps: knownApps)
            assertEquals(doc.behavior(of: mail).placement, .float)
            assertEquals(doc.behavior(of: mailspring).placement, .pin)
        }
    }

    @Test func testRulePlacementPicker() {
        var rule = WindowRuleDraft()
        rule.commands = ["layout floating", "sticky off", "move-node-to-workspace 2"]
        assertEquals(rule.placementCommand, "layout floating")

        rule.setPlacementCommand("sticky on")
        assertEquals(rule.commands, ["sticky on", "move-node-to-workspace 2"])
        assertEquals(rule.placementCommand, "sticky on")

        rule.commands = ["sticky on", "sticky off"]
        assertEquals(rule.placementCommand, "layout floating") // Runs in order: unpinned
        rule.commands = ["sticky on", "layout tiling"]
        assertEquals(rule.placementCommand, "layout tiling")
        rule.commands = ["layout floating", "sticky off"]
        rule.setPlacementCommand("layout floating") // Keeps unpinning windows that an earlier rule pins
        assertEquals(rule.commands, ["layout floating", "sticky off"])
        rule.setPlacementCommand("layout tiling")
        assertEquals(rule.commands, ["layout tiling"])
    }

    @Test func testRulesPinByTitle() {
        let doc = parse(
            """
            [[on-window-detected]]
            if.app-id = 'us.zoom.xos'
            if.window-title-regex-substring = 'meeting'
            check-further-callbacks = true
            run = 'sticky on'
            """,
        )
        #expect(doc.rulesPin(zoom, title: "Zoom Meeting"))
        #expect(!doc.rulesPin(zoom, title: "Zoom Workplace"))
        #expect(!doc.rulesPin(mail, title: "Zoom Meeting"))
        assertEquals(doc.titleRulesPlacement(zoom, title: "Zoom Meeting"), .pin)
        assertEquals(doc.titleRulesPlacement(zoom, title: "Zoom Workplace"), nil)
    }

    @Test func testShortcutStaysWhenAppBecomesPopup() {
        var doc = userDoc()
        doc.setFocusAppKey("alt-c", for: cody)

        doc.setPlacement(.popup, of: cody, knownApps: knownApps)
        let name = doc.scratchpadName(appId: cody.appId)
        #expect(name != nil)
        assertEquals(doc.appShortcutKey(for: cody), "alt-c")
        assertEquals(doc.bindings(mode: mainModeId).first { $0.key == "alt-c" }?.commands, ["scratchpad \(name ?? "")"]) // Hides it too

        doc.setPlacement(.float, of: cody, knownApps: knownApps)
        assertEquals(doc.appShortcutKey(for: cody), "alt-c")
        assertEquals(doc.focusAppKey(for: cody), "alt-c")
    }

    @Test func testPinByEveryWindowRule() {
        var doc = parse(
            """
            [[on-window-detected]]
            check-further-callbacks = true
            run = 'sticky on'
            """,
        )
        assertEquals(doc.behavior(of: mail).placement, .pin)

        doc.setPlacement(.float, of: mail, knownApps: knownApps)
        assertEquals(doc.behavior(of: mail).placement, .float)
        doc.setPlacement(.tile, of: mail, knownApps: knownApps)
        assertEquals(doc.behavior(of: mail).placement, .tile)
        assertEquals(doc.behavior(of: safari).placement, .pin)
    }

    @Test func testSharedExceptionIsDetected() {
        let doc = parse(
            """
            [[on-window-detected]]
            if.app-name-regex-substring = 'Mail'
            if.window-title-regex-substring = 'Login'
            run = 'layout floating'
            """,
        )
        assertEquals(doc.exceptionIndices(mail), [0])
        #expect(doc.isShared(0, mail, knownApps))
        #expect(!doc.isShared(0, mail, [mail]))
    }

    @Test func testEveryOtherApp() {
        var doc = userDoc()
        doc.setEveryOtherAppFloats(false)
        #expect(!doc.everyOtherAppFloats)
        #expect(doc.rules.allSatisfy { !$0.isEveryWindowRule })
        assertEquals(doc.behavior(of: safari).layout, .tile)
        doc.setEveryOtherAppFloats(true)
        #expect(doc.everyOtherAppFloats)
        assertEquals(doc.rules.last?.checkFurtherCallbacks, true)
    }

    private func parse(_ toml: String) -> ConfigDocument {
        var errors: [ConfigParseDiagnostic] = []
        let root = parseToml(toml, &errors)
        assertEquals(errors, [])
        return ConfigDocument(root: root)
    }

    @Test func testSplittingAContinuingSharedRule() {
        var doc = parse(
            """
            [[on-window-detected]]
            if.app-name-regex-substring = 'Mail'
            check-further-callbacks = true
            run = 'move-node-to-workspace 3'
            """,
        )
        doc.setWorkspace("5", of: mail, knownApps: knownApps)
        assertEquals(doc.behavior(of: mail).workspace, "5")
        assertEquals(doc.behavior(of: mailspring).workspace, "3")
        // A second edit changes the same copy
        doc.setWorkspace("4", of: mail, knownApps: knownApps)
        assertEquals(doc.rules.count, 2)
        assertEquals(doc.behavior(of: mail).workspace, "4")
    }

    @Test func testResetKeepsSharedRules() {
        var doc = userDoc()
        #expect(!doc.hasOwnSettings(mail, knownApps: knownApps))
        assertEquals(doc.sharedRuleName(mail, knownApps: knownApps), "Mail")
        doc.setWorkspace("5", of: mail, knownApps: knownApps)
        #expect(doc.hasOwnSettings(mail, knownApps: knownApps))
        doc.resetApp(mail, knownApps: knownApps)
        #expect(doc == userDoc())
    }

    @Test func testCallsFollowWrittenToTheConfig() {
        var doc = parse("")
        doc.setCallsFollow(true, of: mail)
        doc.setOtherWindowsTile(true, of: mail)
        let config = parseConfig(doc.toml)
        assertEquals(config.errors, [])
        assertEquals(config.config.extraWindows, ExtraWindowsConfig(tileApps: [mail.appId], callsFollowApps: defaultCallsFollowApps + [mail.appId]))
    }

    @Test func testLayoutChangeKeepsLaterExceptions() {
        var doc = parse(
            """
            [[on-window-detected]]
            if.app-id = 'com.microsoft.teams2'
            check-further-callbacks = true
            run = 'move-node-to-workspace 3'

            [[on-window-detected]]
            if.app-id = 'com.microsoft.teams2'
            if.window-title-regex-substring = 'Meeting'
            run = 'sticky on'

            [[on-window-detected]]
            check-further-callbacks = true
            run = 'layout floating'
            """,
        )
        doc.setLayout(.tile, of: teams, knownApps: knownApps)
        #expect(doc.rules[0].checkFurtherCallbacks)
        let call = WindowFacts(appId: teams.appId, appName: teams.name, title: "Meeting with Brian", workspace: "")
        assertEquals(ruleVerdicts(doc.rules, call)[1], .runs)
    }

    @Test func testWorkspaceOfMoveCommand() {
        assertEquals(workspaceOfMoveCommand("move-node-to-workspace 3"), "3")
        assertEquals(workspaceOfMoveCommand("move-node-to-workspace --focus-follows-window web"), "web")
        assertEquals(workspaceOfMoveCommand("layout floating"), nil)
    }

    @Test func testGaps() {
        var doc = ConfigDocument()
        doc.setGapValue(20, .betweenWindows, .everyDisplay)
        assertEquals(doc.gap("inner", "horizontal"), GapDraft(defaultValue: 20))
        assertEquals(doc.gap("inner", "vertical"), GapDraft(defaultValue: 20))
        #expect(!doc.hasBuiltInGaps)
        doc.setHasBuiltInGaps(true)
        doc.setGapValue(8, .betweenWindows, .builtIn)
        assertEquals(doc.gap("inner", "horizontal"), GapDraft(defaultValue: 20, perMonitor: [.init(pattern: "built-in", value: 8)]))
        assertEquals(doc.gapValue(.betweenWindows, .builtIn), 8)
        assertEquals(doc.gapValue(.betweenWindows, .everyDisplay), 20)

        let roomy = SpacingPreset.all[2]
        doc.apply(roomy, .everyDisplay)
        #expect(doc.matches(roomy, .everyDisplay))
        #expect(!doc.matches(roomy, .builtIn))
        doc.setHasBuiltInGaps(false)
        #expect(!doc.hasBuiltInGaps)
    }

    @Test func testPlacementResetInheritsDefaultWithoutResettingWorkspaceOrShortcut() {
        var doc = userDoc()
        doc.setWorkspace("5", of: safari, knownApps: knownApps)
        doc.setAppShortcutKey("alt-a", for: safari)
        doc.setPlacement(.tile, of: safari, knownApps: knownApps)
        #expect(doc.behavior(of: safari).placement == .tile)
        #expect(doc.canResetPlacement(safari, knownApps: knownApps))
        doc.resetPlacement(safari, knownApps: knownApps)
        #expect(!doc.canResetPlacement(safari, knownApps: knownApps))
        #expect(doc.behavior(of: safari).placement == .float)
        #expect(doc.behavior(of: safari).workspace == "5")
        #expect(doc.appShortcutKey(for: safari) == "alt-a")
        doc.setEveryOtherAppFloats(false)
        #expect(doc.behavior(of: safari).placement == .tile)
    }

    @Test func testPopupPlacementResetKeepsRulesAndOtherShortcutActions() {
        var doc = userDoc()
        let originalRules = doc.rules
        doc.setAppShortcutKey("cmd-alt-c", for: cody)
        doc.setPlacement(.popup, of: cody, knownApps: knownApps)
        doc.setBinding(mode: "service", key: "c", commands: ["scratchpad cody", "mode main"])
        doc.resetPlacement(cody, knownApps: knownApps)
        #expect(doc.rules == originalRules)
        #expect(doc.behavior(of: cody).workspace == "1")
        #expect(doc.focusAppKey(for: cody) == "cmd-alt-c")
        assertEquals(doc.bindings(mode: "service").first?.commands, ["focus-app com.sourcegraph.cody", "mode main"])
    }

    @Test func testAppShortcutConflictKeepsUnrelatedBindingsAndFlags() {
        var doc = userDoc()
        doc.setBinding(mode: mainModeId, key: "cmd-alt-c", commands: ["focus-app --cycle com.sourcegraph.cody"])
        let original = doc
        #expect(doc.setAppShortcutKey("alt-cmd-c", for: aside) != nil)
        #expect(doc == original)
        #expect(doc.setAppShortcutKey("ctrl-c", for: cody) == nil)
        assertEquals(doc.bindingConflict(for: "ctrl-c")?.commands, ["focus-app --cycle com.sourcegraph.cody"])
        doc.setBinding(mode: mainModeId, key: "cmd-alt-c", commands: ["focus left"])
        #expect(doc.setAppShortcutKey("alt-cmd-c", for: aside, replaceConflict: true) == nil)
        #expect(doc.scratchpadKey("aside") == "alt-cmd-c")
        assertEquals(doc.bindings(mode: mainModeId).map(\.key), ["alt-cmd-c", "ctrl-c"])
    }

    @Test func testFocusAppShortcutsAndConflicts() {
        var doc = userDoc()
        #expect(doc.focusAppKey(for: safari) == nil)
        #expect(!doc.hasOwnSettings(safari, knownApps: knownApps))

        // Assign a focus-app shortcut
        assertEquals(doc.setFocusAppKey("ctrl-alt-cmd-s", for: safari), nil)
        assertEquals(doc.focusAppKey(for: safari), "ctrl-alt-cmd-s")
        #expect(doc.behavior(of: safari).isConfigured)
        #expect(doc.hasOwnSettings(safari, knownApps: knownApps))
        #expect(doc.configuredApps(knownApps: knownApps).contains(safari))

        // Conflict rejected by default, allowed with replaceConflict
        assertEquals(doc.setFocusAppKey("alt-s", for: safari), "⌥S is already used for: scratchpad aside")
        assertEquals(doc.focusAppKey(for: safari), "ctrl-alt-cmd-s")
        assertEquals(doc.setFocusAppKey("alt-s", for: safari, replaceConflict: true), nil)
        assertEquals(doc.focusAppKey(for: safari), "alt-s")
        assertEquals(doc.scratchpadKey("aside"), nil)

        // Reset clears the focus-app binding too
        doc.resetApp(safari, knownApps: knownApps)
        assertEquals(doc.focusAppKey(for: safari), nil)
        #expect(!doc.hasOwnSettings(safari, knownApps: knownApps))
    }

    @Test func testFocusAppQueryParsingAndResolution() {
        assertEquals(focusAppQuery(of: ["focus-app com.apple.Safari"]), "com.apple.Safari")
        assertEquals(focusAppQuery(of: ["focus-app --no-launch --cycle com.apple.Safari", "mode main"]), "com.apple.Safari")
        assertEquals(focusAppQuery(of: ["focus-app 'Microsoft Edge'"]), "Microsoft Edge")
        assertEquals(focusAppQuery(of: ["focus-app \"Microsoft Teams\""]), "Microsoft Teams")
        assertEquals(focusAppQuery(of: ["focus left"]), nil)

        let doc = ConfigDocument()
        assertEquals(doc.resolveApp(query: "com.microsoft.edgemac", knownApps: knownApps), edge)
        assertEquals(doc.resolveApp(query: "Microsoft Edge", knownApps: knownApps), edge)
        assertEquals(doc.resolveApp(query: "microsoft edge", knownApps: knownApps), edge)
    }

    @Test func testAppShortcutSwitchesForPopup() {
        var doc = userDoc()
        assertEquals(doc.setAppShortcutKey("ctrl-alt-cmd-t", for: teams), nil)
        assertEquals(doc.appShortcutKey(for: teams), "ctrl-alt-cmd-t")
        assertEquals(doc.focusAppKey(for: teams), "ctrl-alt-cmd-t")

        // Turning into a Pop-up and assigning a shortcut replaces stray focus-app with scratchpad
        doc.setLayout(.popup, of: teams, knownApps: knownApps)
        assertEquals(doc.setAppShortcutKey("ctrl-alt-cmd-t", for: teams, replaceConflict: true), nil)
        assertEquals(doc.focusAppKey(for: teams), nil)
        assertEquals(doc.scratchpadKey("microsoft-teams"), "ctrl-alt-cmd-t")
        assertEquals(doc.appShortcutKey(for: teams), "ctrl-alt-cmd-t")

        // Clearing removes the active binding
        assertEquals(doc.setAppShortcutKey(nil, for: teams), nil)
        assertEquals(doc.appShortcutKey(for: teams), nil)
    }

    @Test func testGlobalCallsFollowToggle() {
        var doc = parse("")
        #expect(doc.isCallsFollowEnabled)
        doc.setCallsFollowEnabled(false)
        #expect(!doc.isCallsFollowEnabled)
        assertEquals(doc.callsFollowApps, [])
        doc.setCallsFollowEnabled(true)
        #expect(doc.isCallsFollowEnabled)
        assertEquals(doc.callsFollowApps, defaultCallsFollowApps)
    }
}
