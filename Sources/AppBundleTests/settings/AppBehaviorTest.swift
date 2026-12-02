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

    /// Like the user's config: name rules, a calls rule, a scratchpad and floating by default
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

        #expect(!doc.behavior(of: zoom).callsFollow) // Its exception is only for 'meeting'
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

    @Test func testCallsFollow() {
        var doc = userDoc()
        let original = doc
        doc.setCallsFollow(true, of: teams, knownApps: knownApps)
        #expect(doc.behavior(of: teams).callsFollow)
        let callsRule = doc.callsRuleIndex(teams)!
        // It opens calls on the app's workspace, and nothing after it can end sticky
        assertEquals(doc.rules[callsRule].commands, ["move-node-to-workspace 3", "sticky on"])
        assertEquals(doc.rules[callsRule].checkFurtherCallbacks, false)
        let call = WindowFacts(appId: teams.appId, appName: teams.name, title: "Meeting with Brian", workspace: "")
        assertEquals(ruleVerdicts(doc.rules, call)[callsRule], .runs)

        doc.setWorkspace("4", of: teams, knownApps: knownApps)
        assertEquals(doc.rules[doc.callsRuleIndex(teams)!].commands, ["move-node-to-workspace 4", "sticky on"])
        doc.setWorkspace("3", of: teams, knownApps: knownApps)

        doc.setCallsFollow(false, of: teams, knownApps: knownApps)
        #expect(doc == original)
    }

    @Test func testCallsRuleKeepsMoveFlagsAndLeavesHandMadeExceptions() {
        var doc = userDoc()
        doc.setCallsFollow(true, of: edge, knownApps: knownApps)
        assertEquals(doc.rules[doc.callsRuleIndex(edge)!].commands, ["move-node-to-workspace --focus-follows-window 2", "sticky on"])

        var handMade = parse(
            """
            [[on-window-detected]]
            if.app-id = 'com.microsoft.teams2'
            if.window-title-regex-substring = 'Meeting'
            run = ['move-node-to-workspace 5', 'sticky on']
            """,
        )
        handMade.setWorkspace("2", of: teams, knownApps: knownApps)
        assertEquals(handMade.rules[0].commands, ["move-node-to-workspace 5", "sticky on"])
        #expect(!handMade.behavior(of: teams).callsFollow)
        handMade.setCallsFollow(false, of: teams, knownApps: knownApps)
        assertEquals(handMade.rules[0].commands, ["move-node-to-workspace 5", "sticky on"])
    }

    @Test func testCallsToggleChangesItsOwnRule() {
        var doc = userDoc()
        let original = doc
        doc.setCallsFollow(true, of: teams, knownApps: knownApps)
        // A narrower exception, made by hand before it
        var meeting = WindowRuleDraft()
        meeting.appId = teams.appId
        meeting.windowTitleRegexSubstring = "Meeting"
        meeting.commands = ["move-node-to-workspace 5", "sticky on"]
        var rules = doc.rules
        rules.insert(meeting, at: doc.callsRuleIndex(teams)!)
        doc.rules = rules
        #expect(doc.isGeneratedCallsRule(doc.callsRuleIndex(teams)!))
        doc.setWorkspace("4", of: teams, knownApps: knownApps)
        assertEquals(doc.rules[doc.callsRuleIndex(teams)!].commands, ["move-node-to-workspace 4", "sticky on"])
        doc.setWorkspace("3", of: teams, knownApps: knownApps)
        doc.setCallsFollow(false, of: teams, knownApps: knownApps)
        rules = doc.rules
        rules.removeAll { $0 == meeting }
        doc.rules = rules
        #expect(doc == original)
    }

    @Test func testCallsFollowAfterANarrowerException() {
        var doc = parse(
            """
            [[on-window-detected]]
            if.app-id = 'com.microsoft.teams2'
            if.window-title-regex-substring = 'Meeting'
            run = ['move-node-to-workspace 5', 'sticky on']
            """,
        )
        #expect(!doc.behavior(of: teams).callsFollow)
        doc.setCallsFollow(true, of: teams, knownApps: knownApps)
        #expect(doc.behavior(of: teams).callsFollow)
        assertEquals(doc.rules.count, 2)
        assertEquals(doc.rules[0].commands, ["move-node-to-workspace 5", "sticky on"])
        #expect(doc.isGeneratedCallsRule(1))
        let huddle = WindowFacts(appId: teams.appId, appName: teams.name, title: "Huddle", workspace: "")
        assertEquals(ruleVerdicts(doc.rules, huddle)[1], .runs)
        let meeting = WindowFacts(appId: teams.appId, appName: teams.name, title: "Meeting", workspace: "")
        assertEquals(ruleVerdicts(doc.rules, meeting)[0], .runs)
    }

    @Test func testCallsStayStickyForATiledApp() {
        var doc = userDoc()
        doc.setLayout(.tile, of: teams, knownApps: knownApps)
        doc.setCallsFollow(true, of: teams, knownApps: knownApps)
        let call = WindowFacts(appId: teams.appId, appName: teams.name, title: "Meeting with Brian", workspace: "")
        let verdicts = ruleVerdicts(doc.rules, call)
        let commands = doc.rules.indices.filter { verdicts[$0] == .runs }.flatMap { doc.rules[$0].commands }
        assertEquals(commands.last, "sticky on")
        #expect(!commands.contains("layout tiling"))
        assertEquals(doc.behavior(of: teams).layout, .tile)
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
        assertEquals(doc.bindings(mode: mainModeId).map(\.key), ["alt-s"]) // Its shortcut is gone too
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

    @Test func testOnlyCallRulesAreCallsFollow() {
        var doc = parse(
            """
            [[on-window-detected]]
            if.app-name-regex-substring = 'Mail'
            if.window-title-regex-substring = 'Login'
            run = 'sticky on'
            """,
        )
        #expect(!doc.behavior(of: mail).callsFollow)
        doc.setCallsFollow(false, of: mail, knownApps: knownApps)
        assertEquals(doc.rules.count, 1)
        #expect(doc.behavior(of: zoom).callsFollow == false)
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
}
