import Common
import Foundation

/// Writes a config in a canonical layout: known keys in a fixed order, grouped into commented sections.
/// The TOML reader doesn't preserve comments or the order of keys, so the layout is decided here. See: SettingsModel
func writeConfigToml(_ root: OrderedJson.JsonDict) -> String {
    var writer = ConfigTomlWriter()
    writer.writeRoot(root)
    return writer.lines.joined(separator: "\n") + "\n"
}

let configFileHeader = """
    # AeroSpace config. Reference: https://nikitabobko.github.io/AeroSpace/guide
    # This file is written by the AeroSpace Settings window. Hand edits are welcome,
    # but Settings rewrites the layout and drops custom comments when it saves.
    """

private let topLevelKeyOrder = [
    "config-version",
    "start-at-login",
    "auto-reload-config",
    "after-login-command",
    "after-startup-command",
    "on-focus-changed",
    "on-focused-monitor-changed",
    "on-mode-changed",
    "exec-on-workspace-change",
    "enable-normalization-flatten-containers",
    "enable-normalization-opposite-orientation-for-nested-containers",
    "default-root-container-layout",
    "default-root-container-orientation",
    "accordion-padding",
    "automatically-unhide-macos-hidden-apps",
    "persistent-workspaces",
    // Tables
    "focus-follows-mouse",
    "exec",
    "key-mapping",
    "gaps",
    "focused-border",
    "workspace-to-monitor-force-assignment",
    "scratchpad",
    "mode",
    "on-window-detected",
]

private let sectionComments: [String: String] = [
    "gaps": "# Gaps between windows (inner) and between windows and monitor edges (outer)",
    "focused-border": "# Border around the focused window",
    "workspace-to-monitor-force-assignment": "# Workspace -> monitor patterns. The first matching pattern wins",
    "scratchpad": "# Apps that live in the scratchpad. See 'aerospace scratchpad --help'",
    "mode": "# Key bindings",
    "on-window-detected": "# Rules for new windows, checked from top to bottom",
    "key-mapping": "# Keyboard layout",
]

/// Paths are table keys, with "*" matching any key and "[]" standing for an element of an array
private let keyOrders: [[String]: [String]] = [
    []: topLevelKeyOrder,
    ["gaps"]: ["inner", "outer"],
    ["gaps", "inner"]: ["horizontal", "vertical"],
    ["gaps", "outer"]: ["left", "bottom", "top", "right"],
    ["focused-border"]: ["width", "color", "floating-color", "radius"],
    ["scratchpad", "*"]: ["app-id", "width-percent", "height-percent"],
    ["mode"]: [mainModeId],
    ["on-window-detected", "[]"]: ["if", "check-further-callbacks", "run"],
    ["on-window-detected", "[]", "if"]: [
        "app-id", "app-name-regex-substring", "window-title-regex-substring", "workspace", "during-aerospace-startup",
    ],
]

/// Tables whose children are written as separate `[a.b]` tables instead of `b.key = value` lines
private func isCollectionOfTables(_ path: [String]) -> Bool {
    path == ["mode"] || path == ["scratchpad"] || (path.count == 2 && path[0] == "mode")
}

private func orderedKeys(_ dict: OrderedJson.JsonDict, _ path: [String]) -> [String] {
    let order = keyOrders[path] ?? keyOrders.first { pattern, _ in
        pattern.count == path.count && zip(pattern, path).allSatisfy { $0 == "*" || $0 == $1 }
    }?.value ?? []
    let known = order.filter { dict[$0] != nil }
    let rest = dict.keys.filter { !order.contains($0) }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    return known + rest
}

private struct ConfigTomlWriter {
    var lines: [String] = []

    mutating func writeRoot(_ root: OrderedJson.JsonDict) {
        lines.append(configFileHeader)
        let keys = orderedKeys(root, [])
        var wroteBlankLine = false
        for key in keys where !isTable(root[key]) && !isArrayOfTables(root[key]) {
            if !wroteBlankLine {
                lines.append("")
                wroteBlankLine = true
            }
            writeEntry(tomlKey(key), root[key].orDie())
        }
        for key in keys {
            let value = root[key].orDie()
            if let table = value.asDictOrNil {
                lines.append("")
                if let comment = sectionComments[key] { lines.append(comment) }
                writeTable([key], table)
            } else if isArrayOfTables(value) {
                lines.append("")
                if let comment = sectionComments[key] { lines.append(comment) }
                for (index, element) in (value.asArrayOrNil ?? []).enumerated() {
                    if index > 0 { lines.append("") }
                    lines.append("[[\(tomlKey(key))]]")
                    writeEntries(element.asDictOrNil ?? [:], [key, "[]"])
                }
            }
        }
    }

    private mutating func writeTable(_ path: [String], _ table: OrderedJson.JsonDict) {
        if isCollectionOfTables(path) && !table.isEmpty {
            let keys = orderedKeys(table, path)
            let plainKeys = keys.filter { !isTable(table[$0]) }
            if !plainKeys.isEmpty {
                lines.append(tableHeader(path))
                for key in plainKeys { writeEntry(tomlKey(key), table[key].orDie()) }
            }
            for (index, key) in keys.enumerated() {
                guard let child = table[key]?.asDictOrNil else { continue }
                if index > 0 || !plainKeys.isEmpty { lines.append("") }
                writeTable(path + [key], child)
            }
        } else {
            lines.append(tableHeader(path))
            writeEntries(table, path)
        }
    }

    private mutating func writeEntries(_ table: OrderedJson.JsonDict, _ path: [String]) {
        for (key, value) in flattened(table, path) {
            writeEntry(key, value)
        }
    }

    private mutating func writeEntry(_ quotedKey: String, _ value: OrderedJson) {
        let oneLine = "\(quotedKey) = \(inlineValue(value))"
        if oneLine.count > 110, let array = value.asArrayOrNil, array.count > 1 {
            lines.append("\(quotedKey) = [")
            for element in array { lines.append("    \(inlineValue(element)),") }
            lines.append("]")
        } else {
            lines.append(oneLine)
        }
    }

    private func tableHeader(_ path: [String]) -> String {
        "[\(path.map(tomlKey).joined(separator: "."))]"
    }
}

/// Nested non-empty tables become dotted keys: `if.app-id = '...'`. The returned keys are TOML-quoted
private func flattened(_ table: OrderedJson.JsonDict, _ path: [String]) -> [(String, OrderedJson)] {
    var result: [(String, OrderedJson)] = []
    for key in orderedKeys(table, path) {
        let value = table[key].orDie()
        if let child = value.asDictOrNil, !child.isEmpty {
            for (childKey, childValue) in flattened(child, path + [key]) {
                result.append(("\(tomlKey(key)).\(childKey)", childValue))
            }
        } else {
            result.append((tomlKey(key), value))
        }
    }
    return result
}

private func inlineValue(_ value: OrderedJson) -> String {
    switch value {
        case .string(let string): tomlString(string)
        case .int(let int): String(int)
        case .bool(let bool): String(bool)
        case .null: "''"
        case .array(let array): "[" + array.map(inlineValue).joined(separator: ", ") + "]"
        case .dict(let dict):
            dict.isEmpty
                ? "{}"
                : "{ " + flattened(dict, ["{}"]).lazy.map { "\($0) = \(inlineValue($1))" }.joined(separator: ", ") + " }"
    }
}

private func isTable(_ value: OrderedJson?) -> Bool { value?.asDictOrNil != nil }

private func isArrayOfTables(_ value: OrderedJson?) -> Bool {
    guard let array = value?.asArrayOrNil, !array.isEmpty else { return false }
    return array.allSatisfy { $0.asDictOrNil != nil }
}

private let bareKeyCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")

private func tomlKey(_ key: String) -> String {
    isBareKey(key) ? key : basicString(key)
}

private func isBareKey(_ key: String) -> Bool {
    !key.isEmpty && key.unicodeScalars.allSatisfy { bareKeyCharacters.contains($0) }
}

func tomlString(_ string: String) -> String {
    let canBeLiteral = !string.contains("'") && string.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    return canBeLiteral ? "'\(string)'" : basicString(string)
}

private func basicString(_ string: String) -> String {
    var result = "\""
    for scalar in string.unicodeScalars {
        switch scalar {
            case "\\": result += "\\\\"
            case "\"": result += "\\\""
            case "\n": result += "\\n"
            case "\t": result += "\\t"
            case "\r": result += "\\r"
            default:
                if CharacterSet.controlCharacters.contains(scalar) {
                    result += scalar.value > 0xFFFF ? unsafe String(format: "\\U%08X", scalar.value) : unsafe String(format: "\\u%04X", scalar.value)
                } else {
                    result.unicodeScalars.append(scalar)
                }
        }
    }
    return result + "\""
}
