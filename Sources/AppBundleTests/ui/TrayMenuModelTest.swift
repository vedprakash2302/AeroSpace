@testable import AppBundle
import Combine
import Common
import Testing

@MainActor
@Suite
struct TrayMenuModelTest {
    @Test func notifiesOnlyOnChange() {
        let model = TrayMenuModel.shared
        model.update(trayText: "1", trayItems: [item("1")], workspaces: [workspace("1")])
        var notifications = 0
        let subscription = model.objectWillChange.sink { notifications += 1 }
        defer { subscription.cancel() }

        model.update(trayText: "1", trayItems: [item("1")], workspaces: [workspace("1")])
        assertEquals(notifications, 0)

        model.update(trayText: "2", trayItems: [item("2")], workspaces: [workspace("2")])
        assertEquals(notifications, 1)
        assertEquals(model.trayText, "2")
        assertEquals(model.trayItems, [item("2")])
        assertEquals(model.workspaces, [workspace("2")])

        model.update(trayText: "2", trayItems: [item("2")], workspaces: [workspace("2"), workspace("3")])
        assertEquals(notifications, 2)
        assertEquals(model.workspaces, [workspace("2"), workspace("3")])
    }
}

private func item(_ name: String) -> TrayItem {
    TrayItem(type: .workspace, name: name, isActive: true, hasFullscreenWindows: false)
}

private func workspace(_ name: String) -> WorkspaceViewModel {
    WorkspaceViewModel(name: name, suffix: "", isFocused: true, isEffectivelyEmpty: false, isVisible: true, hasFullscreenWindows: false)
}
