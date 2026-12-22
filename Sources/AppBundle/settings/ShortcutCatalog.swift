import Common
import Foundation

/// What a key binding does, in words. Bindings of the same family (focus left/down/up/right, workspace 1…5) are shown
/// as one row in the Shortcuts pane
struct ShortcutMeaning: Equatable {
    enum Group: Int, CaseIterable, Comparable {
        case moveAround, arrange, apps, other

        var title: String {
            switch self {
                case .moveAround: "Move around"
                case .arrange: "Arrange"
                case .apps: "Apps"
                case .other: "Other"
            }
        }

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let group: Group
    /// Identifies the family, e.g. "focus"
    let family: String
    /// Title of the family, e.g. "Focus a neighbouring window"
    let familyTitle: String
    /// Title of the single binding, e.g. "Focus the window on the left"
    let title: String
    /// Order inside the family, e.g. left, down, up, right
    let order: Int
}

private let directions = ["left", "down", "up", "right"]

private func directionTitle(_ direction: String) -> String {
    switch direction {
        case "left": "on the left"
        case "right": "on the right"
        case "up": "above"
        default: "below"
    }
}

/// `nil` if the commands are something custom
func shortcutMeaning(_ commands: [String]) -> ShortcutMeaning? {
    var commands = commands
    // Bindings often return to the main mode afterwards, e.g. in a service mode
    if commands.count > 1 && commands.last == "mode \(mainModeId)" { commands.removeLast() }
    guard commands.count == 1 else { return nil }
    if let query = focusAppQuery(of: commands) {
        return .init(group: .apps, family: "focus-app \(query)", familyTitle: "Focus \(query)", title: "Focus \(query)", order: 0)
    }
    let words = commands[0].split(separator: " ").map(String.init)
    let args = words.dropFirst().filter { !$0.hasPrefix("--") }
    let last = args.last ?? ""
    switch (words.first ?? "", args.count) {
        case ("focus", _) where directions.contains(last):
            return .init(group: .moveAround, family: "focus", familyTitle: "Focus a neighbouring window",
                         title: "Focus the window \(directionTitle(last))", order: directions.firstIndex(of: last)!)
        case ("workspace", 1):
            return .init(group: .moveAround, family: "workspace", familyTitle: "Go to a workspace",
                         title: "Go to workspace \(last)", order: Int(last) ?? 100)
        case ("workspace-back-and-forth", 0):
            return .init(group: .moveAround, family: "back", familyTitle: "Back to the previous workspace",
                         title: "Back to the previous workspace", order: 0)
        case ("move", _) where directions.contains(last):
            return .init(group: .arrange, family: "move", familyTitle: "Move the window",
                         title: "Move the window \(last)", order: directions.firstIndex(of: last)!)
        case ("join-with", 1) where directions.contains(last):
            return .init(group: .arrange, family: "join", familyTitle: "Group with a neighbouring window",
                         title: "Group with the window \(directionTitle(last))", order: directions.firstIndex(of: last)!)
        case ("move-node-to-workspace", 1):
            return .init(group: .arrange, family: "send", familyTitle: "Send the window to a workspace",
                         title: "Send the window to workspace \(last)", order: Int(last) ?? 100)
        case ("move-workspace-to-monitor", 1):
            return .init(group: .arrange, family: "workspaceToMonitor", familyTitle: "Move the workspace to the other display",
                         title: "Move the workspace to the \(last) display", order: 0)
        case ("layout", _) where args.sorted() == ["floating", "tiling"]:
            return .init(group: .arrange, family: "float", familyTitle: "Float or tile the window", title: "Float or tile the window", order: 0)
        case ("layout", _) where args.first == "tiles":
            return .init(group: .arrange, family: "tiles", familyTitle: "Tile side by side", title: "Tile side by side", order: 0)
        case ("layout", _) where args.first == "accordion":
            return .init(group: .arrange, family: "accordion", familyTitle: "Stack as an accordion", title: "Stack as an accordion", order: 0)
        case ("fullscreen", 0):
            return .init(group: .arrange, family: "fullscreen", familyTitle: "Fill the screen", title: "Fill the screen", order: 0)
        case ("sticky", 0):
            return .init(group: .arrange, family: "sticky", familyTitle: "Pin or unpin the window", title: "Pin or unpin the window", order: 0)
        case ("sticky", 1) where last == "on" || last == "off":
            let title = last == "on" ? "Pin the window" : "Unpin the window"
            return .init(group: .arrange, family: "sticky \(last)", familyTitle: title, title: title, order: 0)
        case ("keep-live", 0):
            return .init(group: .arrange, family: "keep-live", familyTitle: "Keep the window live for sharing", title: "Keep the window live for sharing", order: 0)
        case ("center", 0):
            return .init(group: .arrange, family: "center", familyTitle: "Center the window", title: "Center the window", order: 0)
        case ("resize", 2) where args.first == "smart":
            let grows = last.hasPrefix("+")
            return .init(group: .arrange, family: "resize", familyTitle: "Make the window bigger or smaller",
                         title: grows ? "Make the window bigger" : "Make the window smaller", order: grows ? 1 : 0)
        case ("flatten-workspace-tree", 0):
            return .init(group: .arrange, family: "flatten", familyTitle: "Reset the layout", title: "Reset the layout", order: 0)
        case ("close-all-windows-but-current", 0):
            return .init(group: .arrange, family: "closeOthers", familyTitle: "Close the other windows", title: "Close the other windows", order: 0)
        case ("window-panel", 0):
            return .init(group: .arrange, family: "windowPanel", familyTitle: "Show the window panel", title: "Show the window panel", order: 0)
        case ("settings", 0):
            return .init(group: .other, family: "settings", familyTitle: "Open Aeroman Settings", title: "Open Aeroman Settings", order: 0)
        case ("scratchpad", 1):
            return .init(group: .apps, family: "scratchpad \(last)", familyTitle: "Show or hide \(last)", title: "Show or hide \(last)", order: 0)
        case ("mode", 1):
            let title = last == mainModeId ? "Back to normal shortcuts" : "Switch to \(last) shortcuts"
            return .init(group: .other, family: "mode \(last)", familyTitle: title, title: title, order: 0)
        case ("reload-config", 0):
            return .init(group: .other, family: "reload", familyTitle: "Reload configuration", title: "Reload configuration", order: 0)
        default:
            return nil
    }
}

/// A row of the Shortcuts pane: a family of bindings, or a single custom binding
struct ShortcutRow: Identifiable, Equatable {
    let id: String
    let group: ShortcutMeaning.Group
    let title: String
    /// Sorted by `ShortcutMeaning.order`
    let bindings: [KeyBindingDraft]
    let isCustom: Bool

    /// Shared modifiers, if every binding of the row has the same ones. Shown once, followed by the keys
    var sharedModifiers: String? {
        let modifiers = Set(bindings.map { splitNotation($0.key).modifiers })
        return modifiers.count == 1 ? modifiers.first : nil
    }
}

/// `alt-shift-h` -> ("alt-shift", "h")
func splitNotation(_ notation: String) -> (modifiers: String, key: String) {
    guard let dash = notation.lastIndex(of: "-"), dash != notation.startIndex else { return ("", notation) }
    // `alt-minus` has a dash in the middle, `minus` doesn't
    return (String(notation[..<dash]), String(notation[notation.index(after: dash)...]))
}

func shortcutRows(_ bindings: [KeyBindingDraft]) -> [ShortcutRow] {
    var families: [String: (meaning: ShortcutMeaning, bindings: [(Int, KeyBindingDraft)])] = [:]
    var custom: [ShortcutRow] = []
    for binding in bindings {
        if let meaning = shortcutMeaning(binding.commands) {
            families[meaning.family, default: (meaning, [])].bindings.append((meaning.order, binding))
        } else {
            custom.append(ShortcutRow(
                id: "custom \(binding.key)",
                group: .other,
                title: binding.commands.joined(separator: ", "),
                bindings: [binding],
                isCustom: true,
            ))
        }
    }
    let familyRows = families.values.map { meaning, bindings in
        let sorted = bindings.sorted { ($0.0, $0.1.key) < ($1.0, $1.1.key) }.map(\.1)
        return ShortcutRow(
            id: meaning.family,
            group: meaning.group,
            title: sorted.count == 1 ? meaning.title : meaning.familyTitle,
            bindings: sorted,
            isCustom: false,
        )
    }
    let groupOrder = ["focus", "workspace", "back", "move", "send", "join", "float", "sticky", "center", "fullscreen", "resize", "tiles", "accordion"]
    return (familyRows + custom).sorted { lhs, rhs in
        if lhs.group != rhs.group { return lhs.group < rhs.group }
        if lhs.isCustom != rhs.isCustom { return rhs.isCustom }
        let lhsOrder = groupOrder.firstIndex(of: lhs.id) ?? groupOrder.count
        let rhsOrder = groupOrder.firstIndex(of: rhs.id) ?? groupOrder.count
        return lhsOrder != rhsOrder ? lhsOrder < rhsOrder : lhs.title < rhs.title
    }
}
