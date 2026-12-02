import Common
import Foundation

/// Editable config. Wraps the raw TOML tree, so that keys the Settings window doesn't know about survive the round trip.
/// Typed accessors below are used by the Settings window sections
struct ConfigDocument: Equatable {
    var root: OrderedJson.JsonDict

    init(root: OrderedJson.JsonDict = [:]) { self.root = root }

    var toml: String { writeConfigToml(root) }

    /// The order of keys doesn't matter, the same way as in the TOML file
    static func == (lhs: ConfigDocument, rhs: ConfigDocument) -> Bool {
        lhs.root == rhs.root || lhs.toml == rhs.toml
    }

    func get(_ path: [String]) -> OrderedJson? {
        var current: OrderedJson = .dict(root)
        for key in path {
            guard let next = current.asDictOrNil?[key] else { return nil }
            current = next
        }
        return current
    }

    /// `nil` removes the key. Parent tables that become empty are removed too
    mutating func set(_ path: [String], _ value: OrderedJson?) {
        guard let first = path.first else { return }
        root = Self.set(root, first, path.dropFirst(), value) ?? [:]
    }

    private static func set(_ table: OrderedJson.JsonDict, _ key: String, _ rest: ArraySlice<String>, _ value: OrderedJson?) -> OrderedJson.JsonDict? {
        var table = table
        if let next = rest.first {
            let child = table[key]?.asDictOrNil ?? [:]
            table[key] = set(child, next, rest.dropFirst(), value).map(OrderedJson.dict)
        } else {
            table[key] = value
        }
        return table.isEmpty ? nil : table
    }

    // MARK: - Scalars

    func bool(_ key: String) -> Bool? { get([key])?.asBoolOrNil }
    func int(_ key: String) -> Int? { get([key])?.asIntOrNil }
    func string(_ key: String) -> String? { get([key])?.asStringOrNil }

    /// A list of commands can be written as a single string or as an array of strings
    func commands(_ path: [String]) -> [String] { commandList(get(path)) }

    /// Blank commands are kept while they're being typed. The config validation reports them
    mutating func setCommands(_ path: [String], _ commands: [String]) {
        set(path, commands.isEmpty ? nil : commandListJson(commands))
    }

    func strings(_ key: String) -> [String] {
        get([key])?.asArrayOrNil?.compactMap(\.asStringOrNil) ?? []
    }

    var isConfigVersionOutdated: Bool { (int("config-version") ?? 1) < ConfigVersion.max.rawValue }

    /// The latest config version, with the same behavior: the workspaces that version 1 keeps because key bindings
    /// mention them are written down as persistent workspaces
    @MainActor mutating func updateConfigVersion() {
        guard isConfigVersionOutdated else { return }
        let kept = parseConfig(toml).config.persistentWorkspaces.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        set(["config-version"], .int(Int64(ConfigVersion.max.rawValue)))
        if get(["persistent-workspaces"]) == nil && !kept.isEmpty {
            set(["persistent-workspaces"], .array(kept.map { .string($0) }))
        }
    }

    // MARK: - Key bindings

    var modeNames: [String] {
        let names = get(["mode"])?.asDictOrNil?.keys.map { $0 } ?? []
        return [mainModeId] + names.filter { $0 != mainModeId }.sorted()
    }

    func bindings(mode: String) -> [KeyBindingDraft] {
        guard let table = get(["mode", mode, "binding"])?.asDictOrNil else { return [] }
        return table.keys
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { KeyBindingDraft(key: $0, commands: commandList(table[$0])) }
    }

    mutating func setBinding(mode: String, key: String, commands: [String]) {
        set(["mode", mode, "binding", key], commandListJson(commands))
    }

    /// The mode stays, even without bindings
    mutating func removeBinding(mode: String, key: String) {
        var table = get(["mode", mode, "binding"])?.asDictOrNil ?? [:]
        table[key] = nil
        set(["mode", mode, "binding"], .dict(table))
    }

    mutating func renameBinding(mode: String, from oldKey: String, to newKey: String) {
        guard oldKey != newKey, let value = get(["mode", mode, "binding", oldKey]) else { return }
        set(["mode", mode, "binding", oldKey], nil)
        set(["mode", mode, "binding", newKey], value)
    }

    mutating func addMode(_ name: String) {
        if get(["mode", name]) == nil {
            set(["mode", name, "binding"], .dict([:]))
        }
    }

    mutating func removeMode(_ name: String) {
        if name != mainModeId { set(["mode", name], nil) }
    }

    // MARK: - Window rules

    var rules: [WindowRuleDraft] {
        get {
            self.get(["on-window-detected"])?.asArrayOrNil?.map { WindowRuleDraft($0.asDictOrNil ?? [:]) } ?? []
        }
        set {
            self.set(["on-window-detected"], newValue.isEmpty ? nil : .array(newValue.map { .dict($0.json) }))
        }
    }

    // MARK: - Workspaces

    /// Workspace name -> monitor patterns
    var workspaceAssignments: [(workspace: String, patterns: [String])] {
        guard let table = get(["workspace-to-monitor-force-assignment"])?.asDictOrNil else { return [] }
        return table.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { workspace in
            let raw = table[workspace].orDie()
            let patterns = (raw.asArrayOrNil ?? [raw]).compactMap { $0.asStringOrNil ?? $0.asIntOrNil.map(String.init) }
            return (workspace, patterns)
        }
    }

    mutating func setWorkspaceAssignment(_ workspace: String, _ patterns: [String]) {
        let patterns = patterns.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let json = patterns.map { Int($0).map { OrderedJson.int(Int64($0)) } ?? .string($0) }
        let path = ["workspace-to-monitor-force-assignment", workspace]
        switch json.count {
            case 0: set(path, nil)
            case 1: set(path, json[0])
            default: set(path, .array(json))
        }
    }

    // MARK: - Scratchpads

    var scratchpads: [(name: String, scratchpad: Scratchpad)] {
        guard let table = get(["scratchpad"])?.asDictOrNil else { return [] }
        return table.keys.sorted().map { name in
            let raw = table[name]?.asDictOrNil ?? [:]
            let scratchpad = Scratchpad(
                appId: raw["app-id"]?.asStringOrNil ?? "",
                widthPercent: raw["width-percent"]?.asIntOrNil ?? Scratchpad().widthPercent,
                heightPercent: raw["height-percent"]?.asIntOrNil ?? Scratchpad().heightPercent,
            )
            return (name, scratchpad)
        }
    }

    mutating func setScratchpad(_ name: String, _ scratchpad: Scratchpad) {
        var table = get(["scratchpad", name])?.asDictOrNil ?? [:]
        table["app-id"] = .string(scratchpad.appId)
        let defaults = Scratchpad()
        table["width-percent"] = scratchpad.widthPercent == defaults.widthPercent ? nil : .int(Int64(scratchpad.widthPercent))
        table["height-percent"] = scratchpad.heightPercent == defaults.heightPercent ? nil : .int(Int64(scratchpad.heightPercent))
        set(["scratchpad", name], .dict(table))
    }

    mutating func renameScratchpad(from oldName: String, to newName: String) {
        guard oldName != newName, let value = get(["scratchpad", oldName]) else { return }
        set(["scratchpad", oldName], nil)
        set(["scratchpad", newName], value)
        // Keep key bindings pointing to the scratchpad
        for mode in modeNames {
            for binding in bindings(mode: mode) where binding.commands.contains("scratchpad \(oldName)") {
                setBinding(mode: mode, key: binding.key, commands: binding.commands.map { $0 == "scratchpad \(oldName)" ? "scratchpad \(newName)" : $0 })
            }
        }
    }

    // MARK: - Gaps

    func gap(_ group: String, _ side: String) -> GapDraft { GapDraft(get(["gaps", group, side])) }

    mutating func setGap(_ group: String, _ side: String, _ gap: GapDraft) {
        set(["gaps", group, side], gap.json)
    }
}

struct KeyBindingDraft: Equatable {
    var key: String
    var commands: [String]
}

/// One `[[on-window-detected]]` entry
struct WindowRuleDraft: Equatable {
    var appId: String = ""
    var appNameRegexSubstring: String = ""
    var windowTitleRegexSubstring: String = ""
    var workspace: String = ""
    var duringAeroSpaceStartup: Bool? = nil
    /// `if = '<command>'` form. The rule matches when the command succeeds
    var commandCondition: String? = nil
    var checkFurtherCallbacks: Bool = false
    var commands: [String] = []
    /// Keys that the Settings window doesn't know about
    private var unknownIfKeys: OrderedJson.JsonDict = [:]
    private var unknownKeys: OrderedJson.JsonDict = [:]

    init() {}

    init(_ raw: OrderedJson.JsonDict) {
        var raw = raw
        switch raw.removeValue(forKey: "if") {
            case .dict(var matcher):
                appId = matcher.removeValue(forKey: "app-id")?.asStringOrNil ?? ""
                appNameRegexSubstring = matcher.removeValue(forKey: "app-name-regex-substring")?.asStringOrNil ?? ""
                windowTitleRegexSubstring = matcher.removeValue(forKey: "window-title-regex-substring")?.asStringOrNil ?? ""
                workspace = matcher.removeValue(forKey: "workspace")?.asStringOrNil ?? ""
                duringAeroSpaceStartup = matcher.removeValue(forKey: "during-aerospace-startup")?.asBoolOrNil
                unknownIfKeys = matcher
            case .string(let command):
                commandCondition = command
            default:
                break
        }
        checkFurtherCallbacks = raw.removeValue(forKey: "check-further-callbacks")?.asBoolOrNil ?? false
        commands = commandList(raw.removeValue(forKey: "run"))
        unknownKeys = raw
    }

    var json: OrderedJson.JsonDict {
        var result = unknownKeys
        if let commandCondition {
            result["if"] = .string(commandCondition)
        } else {
            var matcher = unknownIfKeys
            if !appId.isEmpty { matcher["app-id"] = .string(appId) }
            if !appNameRegexSubstring.isEmpty { matcher["app-name-regex-substring"] = .string(appNameRegexSubstring) }
            if !windowTitleRegexSubstring.isEmpty { matcher["window-title-regex-substring"] = .string(windowTitleRegexSubstring) }
            if !workspace.isEmpty { matcher["workspace"] = .string(workspace) }
            if let duringAeroSpaceStartup { matcher["during-aerospace-startup"] = .bool(duringAeroSpaceStartup) }
            if !matcher.isEmpty { result["if"] = .dict(matcher) }
        }
        if checkFurtherCallbacks { result["check-further-callbacks"] = .bool(true) }
        result["run"] = commandListJson(commands)
        return result
    }


    /// Human readable summary, e.g. "App ID is us.zoom.xos, title contains 'meeting'"
    var conditionSummary: String {
        if let commandCondition { return "Command succeeds: \(commandCondition)" }
        var parts: [String] = []
        if !appId.isEmpty { parts.append("app ID is \(appId)") }
        if !appNameRegexSubstring.isEmpty { parts.append("app name matches '\(appNameRegexSubstring)'") }
        if !windowTitleRegexSubstring.isEmpty { parts.append("title matches '\(windowTitleRegexSubstring)'") }
        if !workspace.isEmpty { parts.append("on workspace \(workspace)") }
        if let duringAeroSpaceStartup { parts.append(duringAeroSpaceStartup ? "at AeroSpace startup" : "not at startup") }
        return parts.isEmpty ? "Every window" : parts.joined(separator: ", ").capitalizedFirstLetter
    }
}

/// A gap value: a number, or per-monitor numbers with a default
struct GapDraft: Equatable {
    var defaultValue: Int = 0
    var perMonitor: [MonitorGap] = []

    struct MonitorGap: Equatable {
        var pattern: String
        var value: Int
    }

    init(defaultValue: Int = 0, perMonitor: [MonitorGap] = []) {
        self.defaultValue = defaultValue
        self.perMonitor = perMonitor
    }

    init(_ raw: OrderedJson?) {
        if let int = raw?.asIntOrNil {
            defaultValue = int
        } else if let array = raw?.asArrayOrNil {
            defaultValue = array.last?.asIntOrNil ?? 0
            perMonitor = array.dropLast().compactMap { element in
                guard let monitor = element.asDictOrNil?["monitor"]?.asDictOrNil, let (pattern, value) = monitor.first,
                      let value = value.asIntOrNil else { return nil }
                return MonitorGap(pattern: pattern, value: value)
            }
        }
    }

    var json: OrderedJson? {
        let perMonitor = perMonitor.filter { !$0.pattern.isEmpty }
        if perMonitor.isEmpty { return defaultValue == 0 ? nil : .int(Int64(defaultValue)) }
        return .array(perMonitor.map { .dict(["monitor": .dict([$0.pattern: .int(Int64($0.value))])]) } + [.int(Int64(defaultValue))])
    }
}

private func commandList(_ raw: OrderedJson?) -> [String] {
    switch raw {
        case .string(let command): [command]
        case .array(let array): array.compactMap(\.asStringOrNil)
        default: []
    }
}

private func commandListJson(_ commands: [String]) -> OrderedJson {
    commands.count == 1 ? .string(commands[0]) : .array(commands.map(OrderedJson.string))
}

extension String {
    fileprivate var capitalizedFirstLetter: String { prefix(1).uppercased() + dropFirst() }
}
