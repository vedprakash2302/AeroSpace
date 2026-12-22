@testable import AppBundle
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct ShortcutCatalogTest {
    init() { setUpWorkspacesForTests() }

    private func binding(_ key: String, _ commands: String...) -> KeyBindingDraft { KeyBindingDraft(key: key, commands: commands) }

    @Test func testMeanings() {
        assertEquals(shortcutMeaning(["focus --boundaries-action wrap-around-the-workspace left"])?.title, "Focus the window on the left")
        assertEquals(shortcutMeaning(["workspace --auto-back-and-forth 3"])?.title, "Go to workspace 3")
        assertEquals(shortcutMeaning(["move-node-to-workspace 2 --focus-follows-window"])?.title, "Send the window to workspace 2")
        assertEquals(shortcutMeaning(["layout floating tiling", "mode main"])?.title, "Float or tile the window")
        assertEquals(shortcutMeaning(["keep-live"])?.title, "Keep the window live for sharing")
        assertEquals(shortcutMeaning(["sticky on"])?.title, "Pin the window")
        assertEquals(shortcutMeaning(["sticky off", "mode main"])?.title, "Unpin the window")
        assertEquals(shortcutMeaning(["settings"])?.title, "Open Aeroman Settings")
        assertEquals(shortcutMeaning(["scratchpad aside"])?.family, "scratchpad aside")
        assertEquals(shortcutMeaning(["exec-and-forget open -a Mail"]), nil)
        assertEquals(shortcutMeaning(["focus left", "move right"]), nil)
    }

    @Test func testFocusAppMeaning() {
        let expected = ShortcutMeaning(group: .apps, family: "focus-app com.example.App", familyTitle: "Focus com.example.App",
                                       title: "Focus com.example.App", order: 0)
        assertEquals(shortcutMeaning(["focus-app com.example.App"]), expected)
        assertEquals(shortcutMeaning(["focus-app --cycle com.example.App"]), expected)
        assertEquals(shortcutMeaning(["focus-app --no-launch com.example.App", "mode main"]), expected)
        let quoted = ShortcutMeaning(group: .apps, family: "focus-app Microsoft Edge", familyTitle: "Focus Microsoft Edge",
                                     title: "Focus Microsoft Edge", order: 0)
        assertEquals(shortcutMeaning(["focus-app 'Microsoft Edge'"]), quoted)
    }

    @Test func testFamiliesAreGrouped() {
        let rows = shortcutRows([
            binding("alt-l", "focus right"),
            binding("alt-h", "focus left"),
            binding("alt-k", "focus up"),
            binding("alt-j", "focus down"),
            binding("alt-2", "workspace 2"),
            binding("alt-1", "workspace 1"),
            binding("alt-shift-minus", "resize smart -50"),
            binding("alt-shift-equal", "resize smart +50"),
            binding("alt-ctrl-esc", "reload-config", "mode main"),
            binding("alt-o", "exec-and-forget open -a Mail"),
        ])
        assertEquals(rows.map(\.id), ["focus", "workspace", "resize", "reload", "custom alt-o"])
        let focus = rows[0]
        assertEquals(focus.title, "Focus a neighbouring window")
        assertEquals(focus.bindings.map(\.key), ["alt-h", "alt-j", "alt-k", "alt-l"])
        assertEquals(focus.sharedModifiers, "alt")
        assertEquals(rows[1].bindings.map(\.key), ["alt-1", "alt-2"])
        assertEquals(rows[2].bindings.map(\.key), ["alt-shift-minus", "alt-shift-equal"])
        assertEquals(rows[3].title, "Reload configuration")
        #expect(rows[4].isCustom)
    }

    @Test func testSplitNotation() {
        assertEquals(splitNotation("alt-shift-h").modifiers, "alt-shift")
        assertEquals(splitNotation("alt-shift-h").key, "h")
        assertEquals(splitNotation("alt-minus").key, "minus")
        assertEquals(splitNotation("minus").modifiers, "")
        assertEquals(splitNotation("esc").key, "esc")
    }
}
