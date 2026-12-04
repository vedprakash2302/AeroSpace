@testable import AppBundle
import AppKit
import Common
import HotKey
import Testing

@MainActor
@Suite(.serializedGlobally)
struct ConfigDocumentTest {
    init() { setUpWorkspacesForTests() }

    private func doc(_ toml: String) -> ConfigDocument {
        var errors: [ConfigParseDiagnostic] = []
        let root = parseToml(toml, &errors)
        assertEquals(errors, [])
        return ConfigDocument(root: root)
    }

    @Test func testRulesRoundTripAndKeepUnknownKeys() {
        var doc = doc(
            """
            [[on-window-detected]]
            if.app-id = 'com.microsoft.teams2'
            if.future-matcher = 'x'
            check-further-callbacks = true
            run = ['layout floating', 'move-node-to-workspace 3']
            [[on-window-detected]]
            if = 'true'
            run = 'layout tiling'
            """,
        )
        let rules = doc.rules
        assertEquals(rules.count, 2)
        assertEquals(rules[0].appId, "com.microsoft.teams2")
        #expect(rules[0].checkFurtherCallbacks)
        assertEquals(rules[0].commands, ["layout floating", "move-node-to-workspace 3"])
        assertEquals(rules[1].commandCondition, "true")
        assertEquals(rules[1].commands, ["layout tiling"])

        let before = doc
        doc.rules = rules
        assertEquals(doc, before)

        var edited = rules
        edited[0].windowTitleRegexSubstring = "Meeting"
        edited[0].commands.append("sticky on")
        doc.rules = edited.reversed()
        assertEquals(doc.rules[1].windowTitleRegexSubstring, "Meeting")
        assertEquals(doc.get(["on-window-detected"])?.asArrayOrNil?[1].asDictOrNil?["if"]?.asDictOrNil?["future-matcher"], .string("x"))

        doc.rules = []
        assertEquals(doc.get(["on-window-detected"]), nil)
    }

    @Test func testBindings() {
        var doc = doc(
            """
            [mode.main.binding]
            alt-h = 'focus left'
            alt-1 = ['workspace 1', 'mode main']
            """,
        )
        assertEquals(doc.bindings(mode: "main"), [
            KeyBindingDraft(key: "alt-1", commands: ["workspace 1", "mode main"]),
            KeyBindingDraft(key: "alt-h", commands: ["focus left"]),
        ])
        doc.renameBinding(mode: "main", from: "alt-h", to: "ctrl-h")
        doc.setBinding(mode: "main", key: "ctrl-h", commands: ["focus left", "mode main"])
        assertEquals(doc.get(["mode", "main", "binding", "ctrl-h"]), .array([.string("focus left"), .string("mode main")]))
        assertEquals(doc.get(["mode", "main", "binding", "alt-h"]), nil)

        doc.removeBinding(mode: "main", key: "ctrl-h")
        doc.removeBinding(mode: "main", key: "alt-1")
        // The main mode must stay, even when it has no bindings
        assertEquals(doc.get(["mode", "main", "binding"]), .dict([:]))
        #expect(parseConfig(doc.toml).errors.isEmpty)

        doc.addMode("resize")
        assertEquals(doc.modeNames, ["main", "resize"])
        doc.removeMode("resize")
        doc.removeMode("main")
        assertEquals(doc.modeNames, ["main"])
    }

    @Test func testGaps() {
        var doc = doc(
            """
            [gaps]
            inner.horizontal = [{ monitor."built-in" = 20 }, 36]
            outer.top = 4
            """,
        )
        assertEquals(doc.gap("inner", "horizontal"), GapDraft(defaultValue: 36, perMonitor: [.init(pattern: "built-in", value: 20)]))
        assertEquals(doc.gap("outer", "top"), GapDraft(defaultValue: 4))
        assertEquals(doc.gap("outer", "left"), GapDraft(defaultValue: 0))

        doc.setGap("outer", "top", GapDraft(defaultValue: 0))
        assertEquals(doc.get(["gaps", "outer"]), nil)
        doc.setGap("inner", "horizontal", GapDraft(defaultValue: 10))
        assertEquals(doc.get(["gaps", "inner", "horizontal"]), .int(10))
        doc.setGap("outer", "left", GapDraft(defaultValue: 8, perMonitor: [.init(pattern: "dell", value: 30)]))
        let config = parseConfig(doc.toml)
        assertEquals(config.errors, [])
        #expect(config.config.gaps.outer.left != .constant(8))
    }

    @Test func testScratchpadRenameUpdatesBindings() {
        var doc = doc(
            """
            [scratchpad.aside]
            app-id = 'at.studio.AsideBrowser'
            [mode.main.binding]
            alt-s = 'scratchpad aside'
            """,
        )
        doc.setScratchpad("aside", Scratchpad(appId: "at.studio.AsideBrowser", widthPercent: 60, heightPercent: 80))
        assertEquals(doc.get(["scratchpad", "aside"]), .dict(["app-id": .string("at.studio.AsideBrowser"), "width-percent": .int(60)]))
        doc.renameScratchpad(from: "aside", to: "browser")
        assertEquals(doc.scratchpads.map(\.name), ["browser"])
        assertEquals(doc.bindings(mode: "main"), [KeyBindingDraft(key: "alt-s", commands: ["scratchpad browser"])])
        assertEquals(parseConfig(doc.toml).errors, [])
    }

    @Test func testWorkspaceAssignments() {
        var doc = doc(
            """
            [workspace-to-monitor-force-assignment]
            1 = 'main'
            5 = ['secondary', 'main']
            6 = 2
            """,
        )
        assertEquals(doc.workspaceAssignments.map(\.patterns), [["main"], ["secondary", "main"], ["2"]])
        doc.setWorkspaceAssignment("1", ["built-in", " 1 "])
        assertEquals(doc.get(["workspace-to-monitor-force-assignment", "1"]), .array([.string("built-in"), .int(1)]))
        doc.setWorkspaceAssignment("5", [])
        assertEquals(doc.workspaceAssignments.map(\.workspace), ["1", "6"])
    }

    @Test func testBlankCommandRowsAreReported() throws {
        var doc = doc("after-startup-command = ['layout tiles']")
        doc.setCommands(["after-startup-command"], ["layout tiles", " "])
        doc.setBinding(mode: "main", key: "alt-y", commands: [""])
        var rule = WindowRuleDraft()
        rule.commands = [""]
        doc.rules = [rule]
        doc.set(["exec", "env-vars", "EMPTY"], .string(""))
        assertEquals(blankCommandPaths(doc.root), [
            "after-startup-command[1]",
            "mode.main.binding.alt-y",
            "on-window-detected[0].run",
        ])
        doc.setCommands(["after-startup-command"], [])
        assertEquals(doc.get(["after-startup-command"]), nil)

        // The default config has `on-mode-changed = ''`, which is fine
        let defaultToml = try String(contentsOf: projectRoot.appending(component: "docs/config-examples/default-config.toml"), encoding: .utf8)
        assertEquals(blankCommandPaths(self.doc(defaultToml).root), [])
    }

    @Test func testConfigEditorEditsApplyOnceValidAndCanBeUndone() {
        let model = SettingsModel.shared
        let before = model.doc
        model.doc = doc("start-at-login = true\n[mode.main.binding]\nalt-h = 'focus left'")
        model.editRawToml("start-at-login = [")
        model.flushRawEdit()
        #expect(!model.rawErrors.isEmpty)
        assertEquals(model.doc.bool("start-at-login"), true)
        model.editRawToml("start-at-login = false\n[mode.main.binding]\nalt-h = 'focus left'")
        model.flushRawEdit()
        assertEquals(model.rawErrors, [])
        assertEquals(model.doc.bool("start-at-login"), false)
        #expect(model.canUndo)
        // Quick changes are undone together
        model.undo()
        #expect(model.doc == before)
        model.redo()
        assertEquals(model.doc.bool("start-at-login"), false)
        model.doc = before
    }

    @Test func testUpdateConfigVersionKeepsWorkspaces() {
        var document = doc("[mode.main.binding]\nalt-1 = 'workspace 1'\nalt-2 = 'workspace B'")
        #expect(document.isConfigVersionOutdated)
        document.updateConfigVersion()
        #expect(!document.isConfigVersionOutdated)
        assertEquals(document.strings("persistent-workspaces"), ["1", "B"])
        let result = parseConfig(document.toml)
        assertEquals(result.errors.map { $0.description(.error) }, [])
        assertEquals(result.warnings.count, 0)
    }

    @Test func testUnsavedChangesSurviveAReloadCheck() {
        let model = SettingsModel.shared
        let before = model.doc
        model.doc = doc("[mode.main.binding]\nalt-h = ''")
        let invalid = model.doc
        model.reloadIfFileChanged()
        #expect(model.doc == invalid)
        #expect(model.canUndo)
        model.doc = before
    }

    @Test func testInvalidConfigIsNotSaved() {
        let model = SettingsModel.shared
        let before = model.doc
        model.doc = doc("[mode.main.binding]\nalt-h = ''")
        assertEquals(model.saveState, .invalid)
        model.doc = before
    }

    @Test func testRuleVerdicts() {
        var teamsCall = WindowRuleDraft()
        teamsCall.appId = "com.microsoft.teams2"
        teamsCall.windowTitleRegexSubstring = "meeting"
        teamsCall.checkFurtherCallbacks = true
        var teams = WindowRuleDraft()
        teams.appNameRegexSubstring = "teams"
        var everything = WindowRuleDraft()
        everything.checkFurtherCallbacks = true
        var custom = WindowRuleDraft()
        custom.commandCondition = "true"
        let rules = [teamsCall, teams, everything, custom]

        let call = WindowFacts(appId: "com.microsoft.teams2", appName: "Microsoft Teams", title: "Meeting with Brian", workspace: "3")
        assertEquals(ruleVerdicts(rules, call), [.runs, .runs, .shadowed, .unknown])
        let chat = WindowFacts(appId: "com.microsoft.teams2", appName: "Microsoft Teams", title: "Chat | Brian", workspace: "3")
        assertEquals(ruleVerdicts(rules, chat), [.noMatch, .runs, .shadowed, .unknown])
        let finder = WindowFacts(appId: "com.apple.finder", appName: "Finder", title: "Downloads", workspace: "1")
        assertEquals(ruleVerdicts(rules, finder), [.noMatch, .noMatch, .runs, .unknown])
    }

    @Test func testKeyNotation() {
        let mapping = KeyMapping().resolve()
        assertEquals(keyNotation(keyCode: UInt16(Key.h.carbonKeyCode), modifiers: [.option, .shift], mapping), "alt-shift-h")
        assertEquals(keyNotation(keyCode: UInt16(Key.one.carbonKeyCode), modifiers: [], mapping), "1")
        assertEquals(keyNotation(keyCode: UInt16(Key.comma.carbonKeyCode), modifiers: [.command], mapping), "cmd-comma")
        assertEquals(prettyKey("alt-shift-h"), "⌥⇧H")
        assertEquals(prettyKey("ctrl-alt-cmd-semicolon"), "⌃⌥⌘;")
        assertEquals(prettyKey("esc"), "⎋")
        assertEquals(keycapLabels("cmd-alt-w"), ["⌥", "⌘", "W"])
        assertEquals(keycapLabels("alt-minus"), ["⌥", "-"])
    }

    @Test func testSettingsCommandParses() {
        #expect(parseCommand("settings").errorOrNil == nil)
        #expect(parseCommand("settings apps").errorOrNil == nil)
        #expect(parseCommand("settings config").errorOrNil == nil)
        #expect(parseCommand("settings nope").errorOrNil != nil)
        assertEquals(Set(settingsSectionNames), Set(SettingsSection.allCases.map(\.rawValue) + ["config"]))
        #expect(parseCommand("window-panel").errorOrNil == nil)
        #expect(parseCommand("window-panel nope").errorOrNil != nil)
    }

    @Test func testReleaseViewCachesClearsIconsAndTransientStateButKeepsUndo() {
        let model = SettingsModel.shared
        let before = model.doc
        model.doc = doc("start-at-login = true")
        model.highlightedAppId = "com.apple.finder"
        model.isShowingConfigEditor = true
        let icon1 = model.icon("com.example.nonexistent-app-for-cache-test")
        let icon2 = model.icon("com.example.nonexistent-app-for-cache-test")
        #expect(icon1 === icon2)

        model.releaseViewCaches()

        assertEquals(model.highlightedAppId, nil)
        assertEquals(model.isShowingConfigEditor, false)
        #expect(model.canUndo)
        assertEquals(model.doc.bool("start-at-login"), true)
        let iconAfter = model.icon("com.example.nonexistent-app-for-cache-test")
        #expect(iconAfter !== icon1)

        model.releaseViewCaches()
        model.doc = before
    }

    @Test func testEndAllKeyRecordingsResetsNestedSuspensions() {
        let model = SettingsModel.shared
        model.beginRecordingKey()
        model.beginRecordingKey()
        #expect(model.isRecordingKey)
        assertEquals(hotkeySuspensions, 2)

        model.endAllKeyRecordings()

        #expect(!model.isRecordingKey)
        assertEquals(hotkeySuspensions, 0)
    }
}
