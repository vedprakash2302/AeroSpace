@testable import AppBundle
import Common
import Foundation
import Testing

@MainActor
@Suite(.serializedGlobally)
struct ConfigTomlWriterTest {
    @Test func testRoundTripOfConfigExamples() throws {
        let dir = projectRoot.appending(component: "docs/config-examples")
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".toml") }
        #expect(!files.isEmpty)
        for file in files {
            let toml = try String(contentsOf: dir.appending(component: file), encoding: .utf8)
            assertRoundTrip(toml)
        }
    }

    @Test func testWrittenFilesAreMarkedAsWrittenBySettings() {
        // Settings only rewrites such a file without the user asking. See: SettingsModel.isFileWrittenBySettings
        #expect(writeConfigToml([:]).hasPrefix(configFileHeader))
        #expect(writeConfigToml(["config-version": .int(2)]).hasPrefix(configFileHeader))
    }

    @Test func testRoundTripOfTrickyValues() {
        assertRoundTrip(
            """
            config-version = 2
            after-startup-command = ["exec-and-forget echo \\"it's\\"", 'layout tiles']
            persistent-workspaces = ['1', '2', 'web.dev']
            exec-on-workspace-change = ['/bin/bash', '-c', 'echo "$AEROSPACE_FOCUSED_WORKSPACE" > /tmp/ws\\tlog']
            [gaps]
            inner.horizontal = [{ monitor."built-in" = 20 }, { monitor.'^dell u3223qe$' = 30 }, 36]
            outer.top = 4
            [workspace-to-monitor-force-assignment]
            1 = 'main'
            'web.dev' = ['secondary', 'main']
            [exec]
            env-vars.PATH = '${HOME}/bin:${PATH}'
            [scratchpad.notes]
            app-id = 'com.apple.Notes'
            width-percent = 50
            [mode.main.binding]
            alt-1 = 'workspace 1'
            alt-enter = ['exec-and-forget open -a Ghostty', 'mode main']
            [mode.service]
            binding = {}
            [[on-window-detected]]
            if.app-id = 'us.zoom.xos'
            if.window-title-regex-substring = 'zoom meeting|webinar'
            check-further-callbacks = true
            run = 'sticky on'
            [[on-window-detected]]
            if = 'true'
            run = ['layout floating']
            """,
        )
    }

    @Test func testRoundTripOfUnusualCharacters() {
        let tag = String(UnicodeScalar(0xE0001)!)
        var root = OrderedJson.JsonDict()
        root["title-\(tag)"] = .string("a\(tag)b\u{0}c\u{7F}d'e\"f\\g\nh")
        var errors: [ConfigParseDiagnostic] = []
        let reread = parseToml(writeConfigToml(root), &errors)
        assertEquals(errors, [])
        assertEquals(reread, root)
    }

    @Test func testCanonicalLayout() {
        var errors: [ConfigParseDiagnostic] = []
        let root = parseToml(
            """
            start-at-login = true
            [[on-window-detected]]
            run = 'layout floating'
            if.app-name-regex-substring = 'Finder'
            [mode.main.binding]
            alt-h = 'focus left'
            [gaps]
            outer.top = 2
            inner.horizontal = 10
            [scratchpad.aside]
            app-id = 'at.studio.AsideBrowser'
            """,
            &errors,
        )
        assertEquals(errors, [])
        let body = writeConfigToml(root).split(separator: "\n", omittingEmptySubsequences: false).drop { $0.hasPrefix("#") }
        assertEquals(body.joined(separator: "\n"), """

            start-at-login = true

            # Gaps between windows (inner) and between windows and monitor edges (outer)
            [gaps]
            inner.horizontal = 10
            outer.top = 2

            # Apps that live in the scratchpad. See 'aerospace scratchpad --help'
            [scratchpad.aside]
            app-id = 'at.studio.AsideBrowser'

            # Key bindings
            [mode.main.binding]
            alt-h = 'focus left'

            # Rules for new windows, checked from top to bottom
            [[on-window-detected]]
            if.app-name-regex-substring = 'Finder'
            run = 'layout floating'

            """)
    }
}

@MainActor
private func assertRoundTrip(_ toml: String, sourceLocation: SourceLocation = #_sourceLocation) {
    var errors: [ConfigParseDiagnostic] = []
    let original = parseToml(toml, &errors)
    assertEquals(errors, [], sourceLocation: sourceLocation)
    let written = writeConfigToml(original)
    var errorsAfter: [ConfigParseDiagnostic] = []
    let reread = parseToml(written, &errorsAfter)
    assertEquals(errorsAfter, [], sourceLocation: sourceLocation)
    assertEquals(reread, original, sourceLocation: sourceLocation)
    assertEquals(parseConfig(written).errors, parseConfig(toml).errors, sourceLocation: sourceLocation)
}
