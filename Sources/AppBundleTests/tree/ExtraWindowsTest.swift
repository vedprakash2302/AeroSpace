@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct ExtraWindowsTest {
    init() {
        setUpWorkspacesForTests()
        config.extraWindows = ExtraWindowsConfig(callsFollowApps: [TestApp.shared.rawAppBundleId.orDie()])
    }

    @Test func testOtherWindowFloatsCentredAtItsOwnSize() async throws {
        let workspace = Workspace.get(byName: name)
        let root = workspace.rootTilingContainer
        assertEquals(TestWindow.new(id: 1, parent: root).focusWindow(), true)
        let other = TestWindow.new(id: 2, parent: root, rect: Rect(topLeftX: 10, topLeftY: 20, width: 800, height: 600))

        await runOnWindowDetected(ifConventional: other)

        assertEquals(root.layoutDescription, .h_tiles([.window(1)]))
        assertEquals(workspace.floatingWindows.map(\.windowId), [2])
        assertEquals(other.extraWindow, .other)
        let rect = try #require(try await other.getAxRect(.nonCancellable))
        assertEquals([rect.topLeftX, rect.topLeftY, rect.width, rect.height], [560, 240, 800, 600])
    }

    @Test func testTheFirstWindowFollowsTheRules() async {
        let root = Workspace.get(byName: name).rootTilingContainer
        let main = TestWindow.new(id: 1, parent: root)
        main.titleForTests = "Chat | Team meeting | Microsoft Teams"

        await runOnWindowDetected(ifConventional: main)

        assertEquals(root.layoutDescription, .h_tiles([.window(1)]))
        assertEquals(main.extraWindow, nil)
        #expect(!main.isSticky)
    }

    @Test func testTileLikeTheMainWindow() async {
        config.extraWindows.tileApps = [TestApp.shared.rawAppBundleId.orDie()]
        let root = Workspace.get(byName: name).rootTilingContainer
        assertEquals(TestWindow.new(id: 1, parent: root).focusWindow(), true)

        await runOnWindowDetected(ifConventional: TestWindow.new(id: 2, parent: root))

        assertEquals(root.layoutDescription, .h_tiles([.window(1), .window(2)]))
    }

    @Test func testTheAppsRuleDoesNotTileOtherWindows() async {
        config.onWindowDetected = appRuleLikeTeams
        let b = Workspace.get(byName: "b")
        TestWindow.new(id: 1, parent: b.rootTilingContainer)
        assertEquals(TestWindow.new(id: 2, parent: Workspace.get(byName: name).rootTilingContainer).focusWindow(), true)
        let other = TestWindow.new(id: 3, parent: Workspace.get(byName: name).rootTilingContainer)

        await runOnWindowDetected(ifConventional: other)

        assertEquals(b.rootTilingContainer.layoutDescription, .h_tiles([.window(1)]))
        assertEquals(b.floatingWindows.map(\.windowId), [3])
    }

    @Test func testARuleAboutTheTitleCanTileIt() async {
        config.onWindowDetected = parseConfig(
            """
            [[on-window-detected]]
            if.window-title-regex-substring = 'Notes'
            run = 'layout tiling'
            """,
        ).config.onWindowDetected
        let root = Workspace.get(byName: name).rootTilingContainer
        assertEquals(TestWindow.new(id: 1, parent: root).focusWindow(), true)
        let notes = TestWindow.new(id: 2, parent: root)
        notes.titleForTests = "Notes"

        await runOnWindowDetected(ifConventional: notes)

        assertEquals(root.layoutDescription, .h_tiles([.window(1), .window(2)]))
    }

    @Test func testLayoutForTheNextDetectedWindowWins() async {
        let root = Workspace.get(byName: name).rootTilingContainer
        assertEquals(TestWindow.new(id: 1, parent: root).focusWindow(), true)

        await parseCommand("layout tiling --for-next-detected-window").cmdOrDie.run(.defaultEnv, .emptyStdin)
        await runOnWindowDetected(ifConventional: TestWindow.new(id: 2, parent: root))

        assertEquals(root.layoutDescription, .h_tiles([.window(1), .window(2)]))
    }

    @Test func testCallFollowsMeDockedInTheCorner() async throws {
        config.onWindowDetected = appRuleLikeTeams
        let workspace = Workspace.get(byName: name)
        TestWindow.new(id: 1, parent: Workspace.get(byName: "b").rootTilingContainer)
        assertEquals(TestWindow.new(id: 2, parent: workspace.rootTilingContainer).focusWindow(), true)
        let call = TestWindow.new(id: 3, parent: workspace.rootTilingContainer)
        call.titleForTests = "Meeting join | Weekly sync | Microsoft Teams"

        await runOnWindowDetected(ifConventional: call)

        assertEquals(workspace.floatingWindows.map(\.windowId), [3]) // Where I am, not on the app's workspace
        #expect(call.isSticky)
        assertEquals(call.extraWindow, .call)
        let rect = try #require(try await call.getAxRect(.nonCancellable))
        assertEquals([rect.topLeftX, rect.topLeftY, rect.width, rect.height], [1344, 702, 576, 378])
        assertEquals(workspace.rootTilingContainer.layoutDescription, .h_tiles([.window(2)]))
    }

    @Test func testCallsOnlyForChosenApps() async {
        config.extraWindows.callsFollowApps = []
        let root = Workspace.get(byName: name).rootTilingContainer
        assertEquals(TestWindow.new(id: 1, parent: root).focusWindow(), true)
        let call = TestWindow.new(id: 2, parent: root)
        call.titleForTests = "Zoom Meeting"

        await runOnWindowDetected(ifConventional: call)

        #expect(!call.isSticky)
        assertEquals(call.extraWindow, .other)
    }

    @Test func testClosingACallLeavesTheTiles() async {
        let root = Workspace.get(byName: name).rootTilingContainer
        assertEquals(TestWindow.new(id: 1, parent: root, adaptiveWeight: 700).focusWindow(), true)
        TestWindow.new(id: 2, parent: root, adaptiveWeight: 1220)
        let call = TestWindow.new(id: 3, parent: root)
        call.titleForTests = "Zoom Meeting"

        await runOnWindowDetected(ifConventional: call)
        call.closeAxWindow()

        assertEquals(root.layoutDescription, .h_tiles([.window(1), .window(2)]))
        assertEquals(root.children.map { $0.getWeight(.h) }, [700, 1220])
    }

    @Test func testCallTitles() {
        #expect(isCallTitle("Meeting join | Weekly sync | Microsoft Teams"))
        #expect(isCallTitle("Zoom Meeting"))
        #expect(isCallTitle("Huddle with Brian"))
        #expect(!isCallTitle("Chat | Eske Team meeting | Microsoft Teams"))
        #expect(!isCallTitle("Calendar"))
    }

    @Test func testGeometry() {
        let area = Rect(topLeftX: 16, topLeftY: 40, width: 1696, height: 1060)
        let centred = centredFrame(CGSize(width: 3000, height: 500), in: area)
        assertEquals([centred.topLeftX, centred.topLeftY, centred.width, centred.height], [16, 320, 1696, 500])
        let size = dockedCallSize(in: area)
        assertEquals([size.width, size.height], [509, 371])
        let docked = dockedCallFrame(CGSize(width: 700, height: 500), in: area) // The app keeps it bigger
        assertEquals([docked.topLeftX, docked.topLeftY], [1012, 600])
    }

    @Test func testParseConfig() {
        let result = parseConfig(
            """
            config-version = 2
            [extra-windows]
            tile-apps = ['com.mitchellh.ghostty']
            calls-follow-apps = []
            """,
        )
        assertEquals(result.errors, [])
        assertEquals(result.config.extraWindows, ExtraWindowsConfig(tileApps: ["com.mitchellh.ghostty"], callsFollowApps: []))
        assertEquals(parseConfig("config-version = 2").config.extraWindows.callsFollowApps, ["com.microsoft.teams2", "us.zoom.xos"])
        assertEquals(parseConfig("[extra-windows]\ntile-apps = 'x'").strErrors, ["[ERROR] extra-windows.tile-apps: Expected type is \'Array\'. But actual type is \'String\'"])
    }

    private var appRuleLikeTeams: [WindowDetectedCallback] {
        parseConfig(
            """
            [[on-window-detected]]
            if.app-id = 'bobko.AeroSpace.test-app'
            run = ['layout tiling', 'move-node-to-workspace b']
            """,
        ).config.onWindowDetected
    }
}
