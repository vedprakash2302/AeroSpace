@testable import AppBundle
import AppKit
import Common
import HotKey
import Testing

@MainActor
@Suite(.serializedGlobally)
struct SettingsRecallTest {
    private let minimum = CGSize(width: 760, height: 520)

    @Test func defaultShortcutReturnsOnlyWhenSettingsIsFocused() throws {
        let bindings = try #require(defaultConfig.modes[mainModeId]?.bindings.values)
        let shortcut = try #require(bindings.first { $0.keyCode == .comma && $0.modifiers == [.control, .option] })
        let settings = try #require(shortcut.commands.flatten().singleOrNil() as? SettingsCommand)
        #expect(settings.destination(for: .hotkeyBinding, settingsFocused: false) == .window(nil))
        #expect(settings.destination(for: .hotkeyBinding, settingsFocused: true) == .previousApp)
        #expect(settings.destination(for: .socketServer(settings.args), settingsFocused: true) == .window(nil))
        let accordion = try #require(bindings.first { $0.keyCode == .comma && $0.modifiers == .option })
        #expect(accordion.commands.flatten().first is LayoutCommand)
    }

    @Test func explicitDestinationsAlwaysOpenEvenFromAHotkey() throws {
        let appearance = try #require(parseCommand(["settings", "look"]).cmdOrNil as? SettingsCommand)
        let config = try #require(parseCommand(["settings", "config"]).cmdOrNil as? SettingsCommand)
        #expect(appearance.destination(for: .hotkeyBinding, settingsFocused: true) == .window(.look))
        #expect(config.destination(for: .hotkeyBinding, settingsFocused: true) == .config)
    }

    @Test func recallRespectsUserPositionAndAvoidsDock() {
        let visible = CGRect(x: 0, y: 62, width: 1440, height: 810)
        let userFrame = CGRect(x: 50, y: 112, width: 936, height: 697)
        #expect(settingsRecallFrame(userFrame, on: visible, minimum: minimum) == userFrame)
        let obscured = userFrame.offsetBy(dx: 0, dy: -80)
        #expect(settingsRecallFrame(obscured, on: visible, minimum: minimum) == userFrame.offsetBy(dx: 0, dy: -50))
    }

    @Test func recallFromRemovedOrLargerScreenFitsCurrentDisplay() {
        let target = CGRect(x: -1280, y: -200, width: 1280, height: 780)
        let otherScreen = CGRect(x: 1500, y: 120, width: 880, height: 620)
        let moved = settingsRecallFrame(otherScreen, on: target, minimum: minimum)
        #expect(moved.size == otherScreen.size)
        #expect(moved.midX == target.midX && moved.midY == target.midY)
        let large = CGRect(x: 0, y: 0, width: 1700, height: 950)
        #expect(settingsRecallFrame(large, on: target, minimum: minimum) == target)
    }
}
