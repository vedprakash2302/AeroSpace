@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct FocusAppCommandTest {
    init() { setUpWorkspacesForTests() }

    @Test func testParse() {
        assertEquals(parseCommand("focus-app").errorOrNil, "ERROR: Argument '<app>' is mandatory")
        assertEquals(parseCommand("focus-app com.example.App --foo").errorOrNil, "ERROR: Unknown flag '--foo'")
        assertEquals(parseCommand("focus-app com.example.App Other").errorOrNil, "ERROR: Unknown argument 'Other'")
        testParseCommandHelp("focus-app --help")
        testParseCommandHelp("focus-app -h")

        assertEquals(parseFocusApp("focus-app com.example.App"), "com.example.App noLaunch=false cycle=false")
        assertEquals(parseFocusApp("focus-app Example"), "Example noLaunch=false cycle=false")
        assertEquals(parseFocusApp("focus-app --no-launch com.example.App"), "com.example.App noLaunch=true cycle=false")
        assertEquals(parseFocusApp("focus-app com.example.App --cycle"), "com.example.App noLaunch=false cycle=true")
        assertEquals(parseFocusApp("focus-app --cycle --no-launch Example"), "Example noLaunch=true cycle=true")
    }

    @Test func testAppMatchTiers() {
        let byName = app(1, bundleId: "com.other.Thing", name: "com.example.app")
        let byCaseInsensitiveBundleId = app(2, bundleId: "COM.EXAMPLE.APP", name: "Other")
        let byExactBundleId = app(3, bundleId: "com.example.App", name: "Example")
        // Exact bundle ID beats case-insensitive bundle ID beats name, whatever the order
        assertEquals(select("com.example.App", [byName, byCaseInsensitiveBundleId, byExactBundleId]), 3)
        assertEquals(select("com.example.App", [byExactBundleId, byCaseInsensitiveBundleId, byName]), 3)
        assertEquals(select("com.example.App", [byName, byCaseInsensitiveBundleId]), 2)
        assertEquals(select("com.example.App", [byName]), 1)
        // A better tier wins even without windows or regular policy
        let exactHelper = app(4, bundleId: "com.example.App", name: "Helper", hasManagedWindows: false, isRegularPolicy: false)
        assertEquals(select("com.example.App", [byCaseInsensitiveBundleId, exactHelper]), 4)
        // Names are case-insensitive
        assertEquals(select("example", [app(5, bundleId: nil, name: "Example")]), 5)
        assertEquals(select("EXAMPLE", [app(5, bundleId: nil, name: "Example")]), 5)
    }

    @Test func testAppPreferences() {
        let helper = app(1, bundleId: "com.example.App", name: "Example", hasManagedWindows: false, isRegularPolicy: false)
        let withWindows = app(2, bundleId: "com.example.App", name: "Example", hasManagedWindows: true, isRegularPolicy: false)
        let regular = app(3, bundleId: "com.example.App", name: "Example", hasManagedWindows: false, isRegularPolicy: true)
        let regularWithWindows = app(4, bundleId: "com.example.App", name: "Example", hasManagedWindows: true, isRegularPolicy: true)
        // Managed windows first, then regular policy
        assertEquals(select("com.example.App", [helper, withWindows]), 2)
        assertEquals(select("com.example.App", [regular, withWindows]), 2)
        assertEquals(select("com.example.App", [helper, regular]), 3)
        assertEquals(select("com.example.App", [helper, withWindows, regular, regularWithWindows]), 4)
        // Stable order otherwise
        let regularWithWindows2 = app(5, bundleId: "com.example.App", name: "Example", hasManagedWindows: true, isRegularPolicy: true)
        assertEquals(select("com.example.App", [regularWithWindows, regularWithWindows2]), 4)
        assertEquals(select("com.example.App", [regularWithWindows2, regularWithWindows]), 5)
    }

    @Test func testNoAppMatches() {
        assertNil(select("com.example.App", []))
        assertNil(select("com.example.App", [app(1, bundleId: "com.example.Other", name: "Other"), app(2, bundleId: nil, name: nil)]))
        assertNil(select("Example", [app(1, bundleId: "com.example.Example", name: "Example App")]))
    }

    @Test func testRunningAppMatches() {
        assertTrue(matchesFocusAppQuery("com.example.App", bundleId: "com.example.App", name: "Example"))
        assertTrue(matchesFocusAppQuery("com.example.app", bundleId: "com.example.App", name: nil))
        assertTrue(matchesFocusAppQuery("EXAMPLE", bundleId: nil, name: "Example"))
        assertFalse(matchesFocusAppQuery("Example", bundleId: "com.example.Example", name: "Example App"))
        assertFalse(matchesFocusAppQuery("Example", bundleId: nil, name: nil))
        // The apps that are left out are the ones that selectRunningAppForFocusApp doesn't pick anyway
        let candidates = [
            app(1, bundleId: "com.other.Thing", name: "com.example.app"),
            app(2, bundleId: "com.example.Other", name: "Other"),
            app(3, bundleId: "COM.EXAMPLE.APP", name: "Other"),
        ]
        let matching = candidates.filter { matchesFocusAppQuery("com.example.App", bundleId: $0.bundleId, name: $0.name) }
        assertEquals(matching.map(\.pid), [1, 3])
        assertEquals(select("com.example.App", matching), select("com.example.App", candidates))
    }

    @Test func testAppBundleMatches() {
        assertTrue(appBundleMatchesFocusAppQuery("example", basename: "Example", bundleId: nil, displayName: nil, bundleName: nil))
        assertTrue(appBundleMatchesFocusAppQuery("com.example.app", basename: "X", bundleId: "com.example.App", displayName: nil, bundleName: nil))
        assertTrue(appBundleMatchesFocusAppQuery("Example Pro", basename: "X", bundleId: nil, displayName: "Example Pro", bundleName: nil))
        assertTrue(appBundleMatchesFocusAppQuery("EXAMPLE", basename: "X", bundleId: nil, displayName: nil, bundleName: "Example"))
        assertFalse(appBundleMatchesFocusAppQuery("Example", basename: "Example Pro", bundleId: "com.example.Pro", displayName: nil, bundleName: nil))
    }

    @Test func testWindowPrefersTheLastFocusedOne() {
        let windows = [window(1, "1"), window(2, "2"), window(3, "3")]
        assertEquals(selectWindow(windows, lastFocused: 3, focusedWorkspace: "1"), 3)
        // The last focused window doesn't count if it's minimized
        let withMinimized = [window(1, "1"), minimized(2)]
        assertEquals(selectWindow(withMinimized, lastFocused: 2, focusedWorkspace: "9"), 1)
        // Nor if it isn't the app's window anymore
        assertEquals(selectWindow(windows, lastFocused: 42, focusedWorkspace: "9"), 1)
    }

    @Test func testWindowPrefersTheFocusedWorkspace() {
        let windows = [window(1, "1"), window(2, "2"), window(3, "3")]
        assertEquals(selectWindow(windows, focusedWorkspace: "2"), 2)
        assertEquals(selectWindow(windows.reversed(), focusedWorkspace: "2"), 2)
    }

    @Test func testWindowFallsBackToTheFirstOne() {
        assertEquals(selectWindow([window(3, "3"), window(1, "1"), window(2, "2")], focusedWorkspace: "9"), 1)
        assertEquals(selectWindow([minimized(1), window(2, "2")], focusedWorkspace: "9"), 2)
        // Windows of hidden apps and the like aren't focusable
        assertEquals(selectWindow([hidden(1, "9"), window(2, "2")], focusedWorkspace: "9"), 2)
    }

    @Test func testWindowFallsBackToAMinimizedOne() {
        assertEquals(selectWindow([minimized(3), minimized(2)], focusedWorkspace: "9"), 2)
        assertEquals(selectWindow([hidden(1, "1"), minimized(3)], lastFocused: 1, focusedWorkspace: "1"), 3)
        assertNil(selectWindow([hidden(1, "1")], focusedWorkspace: "1"))
        assertNil(selectWindow([], focusedWorkspace: "1"))
    }

    @Test func testAlreadyFocusedNeverHides() {
        let windows = [window(1, "1"), window(2, "1"), window(3, "2")]
        assertEquals(selectWindow(windows, lastFocused: 1, focused: 2, focusedWorkspace: "1"), 2)
        assertEquals(selectWindow([window(1, "1")], focused: 1, focusedWorkspace: "1"), 1)
    }

    @Test func testCycle() {
        let windows = [window(3, "2"), window(1, "1"), window(2, "1"), minimized(4)]
        assertEquals(selectWindow(windows, focused: 1, focusedWorkspace: "1", cycle: true), 2)
        assertEquals(selectWindow(windows, focused: 2, focusedWorkspace: "1", cycle: true), 3)
        // Wraps around, skipping the minimized window
        assertEquals(selectWindow(windows, focused: 3, focusedWorkspace: "2", cycle: true), 1)
        // A single window stays focused
        assertEquals(selectWindow([window(1, "1"), minimized(2)], focused: 1, focusedWorkspace: "1", cycle: true), 1)
        // Not focused yet: the usual rules
        assertEquals(selectWindow(windows, lastFocused: 3, focused: 42, focusedWorkspace: "1", cycle: true), 3)
        assertEquals(selectWindow(windows, focused: 42, focusedWorkspace: "1", cycle: true), 1)
    }

    @Test func testResolveWindowlessAppReopenTarget() {
        let runningUrl = URL(filePath: "/Applications/WhatsApp.app")
        let fallbackUrl = URL(filePath: "/Applications/WhatsApp New.app")

        // Terminated app must not be reopened or launched
        assertNil(
            resolveWindowlessAppReopenTarget(
                isTerminated: true,
                bundleURL: runningUrl,
                bundleIdentifier: "net.whatsapp.WhatsApp",
                fileExists: { _ in true },
                urlForBundleId: { _ in fallbackUrl },
            ),
        )

        // Existing bundle URL wins directly without consulting bundle ID lookup
        var lookedUpBundleId = false
        assertEquals(
            resolveWindowlessAppReopenTarget(
                isTerminated: false,
                bundleURL: runningUrl,
                bundleIdentifier: "net.whatsapp.WhatsApp",
                fileExists: { $0 == runningUrl },
                urlForBundleId: { _ in
                    lookedUpBundleId = true
                    return fallbackUrl
                },
            ),
            .openBundle(runningUrl),
        )
        assertFalse(lookedUpBundleId)

        // Stale/moved bundle URL falls back to bundle ID lookup
        assertEquals(
            resolveWindowlessAppReopenTarget(
                isTerminated: false,
                bundleURL: runningUrl,
                bundleIdentifier: "net.whatsapp.WhatsApp",
                fileExists: { _ in false },
                urlForBundleId: { $0 == "net.whatsapp.WhatsApp" ? fallbackUrl : nil },
            ),
            .openBundle(fallbackUrl),
        )

        // Nil bundle URL also uses bundle ID lookup
        assertEquals(
            resolveWindowlessAppReopenTarget(
                isTerminated: false,
                bundleURL: nil,
                bundleIdentifier: "net.whatsapp.WhatsApp",
                fileExists: { _ in false },
                urlForBundleId: { $0 == "net.whatsapp.WhatsApp" ? fallbackUrl : nil },
            ),
            .openBundle(fallbackUrl),
        )

        // When no bundle URL can be resolved, fall back to plain activation
        assertEquals(
            resolveWindowlessAppReopenTarget(
                isTerminated: false,
                bundleURL: nil,
                bundleIdentifier: "net.whatsapp.WhatsApp",
                fileExists: { _ in false },
                urlForBundleId: { _ in nil },
            ),
            .activate,
        )
    }
}

@MainActor
private func parseFocusApp(_ raw: String) -> String? {
    guard case .cmd(.cmd(let cmd)) = parseCommand(raw), let args = cmd.args as? FocusAppCmdArgs else { return nil }
    return "\(args.app.val) noLaunch=\(args.noLaunch) cycle=\(args.cycle)"
}

private func app(
    _ pid: pid_t,
    bundleId: String?,
    name: String?,
    hasManagedWindows: Bool = true,
    isRegularPolicy: Bool = true,
) -> FocusAppRunningAppCandidate {
    FocusAppRunningAppCandidate(pid: pid, bundleId: bundleId, name: name, hasManagedWindows: hasManagedWindows, isRegularPolicy: isRegularPolicy)
}

private func select(_ query: String, _ candidates: [FocusAppRunningAppCandidate]) -> pid_t? {
    selectRunningAppForFocusApp(query, candidates)?.pid
}

private func window(_ id: UInt64, _ workspace: String) -> FocusAppWindowCandidate {
    FocusAppWindowCandidate(windowId: OpaqueWindowId(id), isWorkspaceBound: true, isMinimized: false, workspaceName: workspace)
}

private func minimized(_ id: UInt64) -> FocusAppWindowCandidate {
    FocusAppWindowCandidate(windowId: OpaqueWindowId(id), isWorkspaceBound: false, isMinimized: true, workspaceName: nil)
}

private func hidden(_ id: UInt64, _ workspace: String) -> FocusAppWindowCandidate {
    FocusAppWindowCandidate(windowId: OpaqueWindowId(id), isWorkspaceBound: false, isMinimized: false, workspaceName: workspace)
}

private func selectWindow(
    _ candidates: [FocusAppWindowCandidate],
    lastFocused: UInt64? = nil,
    focused: UInt64? = nil,
    focusedWorkspace: String,
    cycle: Bool = false,
) -> UInt64? {
    let chosen = selectWindowForFocusApp(
        candidates,
        lastFocusedId: lastFocused.map { OpaqueWindowId($0) },
        currentFocusId: focused.map { OpaqueWindowId($0) },
        focusedWorkspaceName: focusedWorkspace,
        cycle: cycle,
    )
    return chosen?.rawId
}
