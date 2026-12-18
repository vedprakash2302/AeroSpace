@testable import AppBundle
import Common
import SwiftUI
import Testing

@MainActor
@Suite
struct MenuBarImageCacheTest {
    @Test func hit() {
        let cache = MenuBarImageCache<MenuBarRenderKey, String>()
        cache.insert("image", for: key())
        assertEquals(cache.value(for: key()), "image")
        assertEquals(cache.count, 1)
    }

    @Test func missOnChangeOfWhatTheIconShows() {
        let cache = MenuBarImageCache<MenuBarRenderKey, String>()
        cache.insert("image", for: key())
        assertNil(cache.value(for: key(style: .systemText)))
        assertNil(cache.value(for: key(colorScheme: .dark)))
        assertNil(cache.value(for: key(color: .red)))
        assertNil(cache.value(for: key(hasWarnings: true)))
        assertNil(cache.value(for: key(trayItems: [item("2", isActive: true)])))
        assertNil(cache.value(for: key(trayItems: [item("1", isActive: true, hasFullscreenWindows: true)])))
        assertEquals(cache.value(for: key()), "image")
    }

    @Test func onlyWhatTheStyleShowsCounts() {
        // The text styles show only the text
        assertEquals(key(style: .monospacedText, trayItems: [item("2", isActive: true)]), key(style: .monospacedText))
        assertNotEquals(key(style: .monospacedText, trayText: "2"), key(style: .monospacedText))
        // The squares show only the tray items
        assertEquals(key(style: .squares, trayText: "2"), key(style: .squares))
        assertEquals(key(style: .squares, workspaces: [workspace("3", isEmpty: false)]), key(style: .squares))
        // E.g. the apps of a workspace
        assertEquals(
            key(style: .i3, workspaces: [workspace("3", isEmpty: false, suffix: " - Finder")]),
            key(style: .i3, workspaces: [workspace("3", isEmpty: false, suffix: " - Terminal")]),
        )
    }

    @Test func missOnWorkspaceChange() {
        let cache = MenuBarImageCache<MenuBarRenderKey, String>()
        let workspaces = [workspace("1", isFocused: true, isVisible: true), workspace("2"), workspace("3", isEmpty: false)]
        cache.insert("i3", for: key(style: .i3, workspaces: workspaces))
        cache.insert("i3Ordered", for: key(style: .i3Ordered, workspaces: workspaces))
        assertEquals(cache.value(for: key(style: .i3, workspaces: workspaces)), "i3")
        assertEquals(cache.value(for: key(style: .i3Ordered, workspaces: workspaces)), "i3Ordered")

        // A window was moved to workspace 2
        let changed = [workspace("1", isFocused: true, isVisible: true), workspace("2", isEmpty: false), workspace("3", isEmpty: false)]
        assertNil(cache.value(for: key(style: .i3, workspaces: changed)))
        assertNil(cache.value(for: key(style: .i3Ordered, workspaces: changed)))
        // A window of workspace 3 went fullscreen
        let fullscreen = [workspace("1", isFocused: true, isVisible: true), workspace("2"), workspace("3", isEmpty: false, hasFullscreenWindows: true)]
        assertNil(cache.value(for: key(style: .i3, workspaces: fullscreen)))
        assertNil(cache.value(for: key(style: .i3Ordered, workspaces: fullscreen)))
        // An empty workspace that isn't shown changed
        let hidden = [workspace("1", isFocused: true, isVisible: true), workspace("2", suffix: " - Display"), workspace("3", isEmpty: false)]
        assertEquals(cache.value(for: key(style: .i3, workspaces: hidden)), "i3")
        assertEquals(cache.value(for: key(style: .i3Ordered, workspaces: hidden)), "i3Ordered")
    }

    @Test func modeItemOfOrderedStyle() {
        let mode = TrayItem(type: .mode, name: "S", isActive: true, hasFullscreenWindows: false)
        // Only the mode of the tray items is shown
        assertEquals(key(style: .i3Ordered, trayItems: [mode, item("2", isActive: true)]), key(style: .i3Ordered, trayItems: [mode]))
        assertNotEquals(key(style: .i3Ordered, trayItems: [mode]), key(style: .i3Ordered))
    }

    @Test func leastRecentlyUsedIsEvicted() {
        let cache = MenuBarImageCache<Int, String>(maxEntries: 3)
        cache.insert("1", for: 1)
        cache.insert("2", for: 2)
        cache.insert("3", for: 3)
        assertEquals(cache.value(for: 1), "1") // 2 is the least recently used now
        cache.insert("4", for: 4)
        assertEquals(cache.count, 3)
        assertNil(cache.value(for: 2))
        assertEquals(cache.value(for: 1), "1")
        assertEquals(cache.value(for: 3), "3")
        assertEquals(cache.value(for: 4), "4")
        // Replacing a value doesn't evict anything
        cache.insert("4'", for: 4)
        assertEquals(cache.count, 3)
        assertEquals(cache.value(for: 4), "4'")
    }

    @Test func keyDistinguishesKeptOpenPopups() {
        assertNotEquals(key(hasKeptOpenPopups: false), key(hasKeptOpenPopups: true))
    }

    @Test func keyDistinguishesKeptLiveWindows() {
        assertNotEquals(key(hasKeptLiveWindows: false), key(hasKeptLiveWindows: true))
    }

    @Test func boundedByDefault() {
        let cache = MenuBarImageCache<Int, Int>()
        for i in 0 ..< 100 {
            cache.insert(i, for: i)
        }
        assertEquals(cache.count, cache.maxEntries)
        assertEquals(cache.maxEntries, 64)
        assertNil(cache.value(for: 35))
        assertEquals(cache.value(for: 36), 36)
        assertEquals(cache.value(for: 99), 99)
    }
}

private func key(
    style: MenuBarStyle = .squares,
    color: Color? = nil,
    colorScheme: ColorScheme = .light,
    hasWarnings: Bool = false,
    hasKeptOpenPopups: Bool = false,
    hasKeptLiveWindows: Bool = false,
    trayText: String = "1",
    trayItems: [TrayItem] = [item("1", isActive: true)],
    workspaces: [WorkspaceViewModel] = [workspace("1", isFocused: true, isVisible: true)],
) -> MenuBarRenderKey {
    MenuBarRenderKey(
        style: style,
        color: color,
        colorScheme: colorScheme,
        hasWarnings: hasWarnings,
        hasKeptOpenPopups: hasKeptOpenPopups,
        hasKeptLiveWindows: hasKeptLiveWindows,
        trayText: trayText,
        trayItems: trayItems,
        workspaces: workspaces,
    )
}

private func item(_ name: String, isActive: Bool = false, hasFullscreenWindows: Bool = false) -> TrayItem {
    TrayItem(type: .workspace, name: name, isActive: isActive, hasFullscreenWindows: hasFullscreenWindows)
}

private func workspace(
    _ name: String,
    isFocused: Bool = false,
    isEmpty: Bool = true,
    isVisible: Bool = false,
    hasFullscreenWindows: Bool = false,
    suffix: String = "",
) -> WorkspaceViewModel {
    WorkspaceViewModel(
        name: name,
        suffix: suffix,
        isFocused: isFocused,
        isEffectivelyEmpty: isEmpty,
        isVisible: isVisible,
        hasFullscreenWindows: hasFullscreenWindows,
    )
}
