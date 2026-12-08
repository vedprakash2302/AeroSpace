import AppKit
import Common

/// An app as shown in the Apps pane
struct AppIdentity: Hashable, Identifiable {
    let appId: String
    let name: String

    var id: String { appId }
}

/// How an app's windows are handled, worked out from the window rules the same way AeroSpace runs them
struct AppBehavior: Equatable {
    enum Layout: Equatable {
        case tile, float
        /// Scratchpad
        case popup
    }

    var layout: Layout = .tile
    /// The app's own rule decides the layout. Otherwise it comes from the rule for every other app, or AeroSpace's default
    var hasOwnLayout = false
    /// nil: windows open on the current workspace
    var workspace: String? = nil
    /// Call and meeting windows float on every workspace, docked in a corner. See: handleExtraWindow
    var callsFollow = false
    /// Other windows tile like the main window, instead of floating over the tiles
    var otherWindowsTile = false
    /// Every window of the app is sticky, by its own rule or another one
    var alwaysSticky = false
    /// The app has a rule of its own, a scratchpad or settings for its other windows
    var isConfigured = false

    var placement: Placement {
        switch layout {
            case .tile: .tile
            case .float: alwaysSticky ? .pin : .float
            case .popup: .popup
        }
    }
}

/// Where a window lives, as one choice: in the grid, free on one workspace, free on every workspace, or a pop-up
enum Placement: String, CaseIterable, Identifiable {
    case tile, float, pin, popup

    var id: String { rawValue }

    var title: String {
        switch self {
            case .tile: "Tile"
            case .float: "Float"
            case .pin: "Pin"
            case .popup: "Pop-up"
        }
    }

    var systemImage: String {
        switch self {
            case .tile: "rectangle.split.2x1"
            case .float: "macwindow"
            case .pin: "pin.fill"
            case .popup: "rectangle.center.inset.filled"
        }
    }

    /// Short enough for three buttons side by side
    var explanation: String {
        switch self {
            case .tile: "In the grid"
            case .float: "This workspace"
            case .pin: "Every workspace"
            case .popup: "Hides on click away"
        }
    }

    var help: String {
        switch self {
            case .tile: "Tile: arranged automatically in the workspace's grid"
            case .float: "Float: a free window you can move and size, on one workspace"
            case .pin: "Pin: a free window that stays visible on every workspace of its display"
            case .popup: "Pop-up: shows over the current workspace on its shortcut, hides when you press it again or click away"
        }
    }
}

extension WindowRuleDraft {
    /// The rule's only condition is the app (by ID or by name)
    var isAppWideRule: Bool {
        commandCondition == nil && windowTitleRegexSubstring.isEmpty && workspace.isEmpty && duringAeroSpaceStartup == nil &&
            (appId.isEmpty != appNameRegexSubstring.isEmpty)
    }

    @MainActor func targets(_ app: AppIdentity) -> Bool {
        if !appId.isEmpty { return appId == app.appId && appNameRegexSubstring.isEmpty }
        guard !appNameRegexSubstring.isEmpty, let regex = CaseInsensitiveRegex.new(appNameRegexSubstring).getIgnoringErrorsOrNil() else {
            return false
        }
        return app.name.contains(caseInsensitiveRegex: regex)
    }

    /// No condition at all
    var isEveryWindowRule: Bool {
        commandCondition == nil && appId.isEmpty && appNameRegexSubstring.isEmpty && windowTitleRegexSubstring.isEmpty &&
            workspace.isEmpty && duringAeroSpaceStartup == nil
    }

    /// The placement that the rule's commands leave a window in, as the rule pickers show it: "layout tiling",
    /// "layout floating", "sticky on" (a pinned window floats), or "" if they don't set one. The commands run in order
    var placementCommand: String {
        commands.reduce("") { result, command in
            switch command {
                case "layout tiling", "sticky on": command
                case "layout floating": result == "sticky on" ? result : command // A pinned window floats already
                case "sticky off": result == "sticky on" ? "layout floating" : result
                default: result
            }
        }
    }

    /// Replaces the rule's placement commands. Float keeps a `sticky off`, which unpins windows that an earlier rule pins
    mutating func setPlacementCommand(_ placement: String) {
        let unpins = placement == "layout floating" && commands.contains("sticky off")
        commands.removeAll(where: isPlacementCommand)
        if unpins { commands.insert("sticky off", at: 0) }
        if !placement.isEmpty { commands.insert(placement, at: 0) }
    }

    /// Exceptions of an app: rules about some of its windows, by title
    @MainActor func isException(of app: AppIdentity) -> Bool {
        commandCondition == nil && !windowTitleRegexSubstring.isEmpty && workspace.isEmpty && duringAeroSpaceStartup == nil &&
            (appId.isEmpty != appNameRegexSubstring.isEmpty) && targets(app)
    }
}

private let moveToWorkspacePrefix = "move-node-to-workspace "

/// `move-node-to-workspace --focus-follows-window 3` -> 3
func workspaceOfMoveCommand(_ command: String) -> String? {
    guard command.hasPrefix(moveToWorkspacePrefix) else { return nil }
    return command.dropFirst(moveToWorkspacePrefix.count).split(separator: " ").first { !$0.hasPrefix("--") }.map(String.init)
}

/// Extracts `<app>` from `["focus-app", ...]` (allowing flags like `--no-launch`, `--cycle`, and trailing `mode main`)
func focusAppQuery(of commands: [String]) -> String? {
    var commands = commands
    if commands.count > 1 && commands.last == "mode \(mainModeId)" { commands.removeLast() }
    guard commands.count == 1 else { return nil }
    let trimmed = commands[0].trimmingCharacters(in: .whitespaces)
    guard trimmed.hasPrefix("focus-app ") else { return nil }
    let rest = String(trimmed.dropFirst("focus-app ".count)).trimmingCharacters(in: .whitespaces)
    var tokens = rest
    while tokens.hasPrefix("--") {
        guard let space = tokens.firstIndex(where: \.isWhitespace) else { return nil }
        tokens = String(tokens[space...]).trimmingCharacters(in: .whitespaces)
    }
    guard !tokens.isEmpty else { return nil }
    if (tokens.hasPrefix("'") && tokens.hasSuffix("'") && tokens.count >= 2) ||
        (tokens.hasPrefix("\"") && tokens.hasSuffix("\"") && tokens.count >= 2)
    {
        return String(tokens.dropFirst().dropLast())
    }
    return tokens
}

/// Quotes an argument for an AeroSpace command string when it contains whitespace
func formatFocusAppCommand(appId: String) -> String {
    if appId.contains(where: \.isWhitespace) {
        return "focus-app '\(appId.replacing("'", with: ""))'"
    }
    return "focus-app \(appId)"
}

private func layoutOfCommand(_ command: String) -> AppBehavior.Layout? {
    switch command {
        case "layout floating": .float
        case "layout tiling": .tile
        default: nil
    }
}

/// A command that decides whether the window tiles, floats or is pinned
private func isPlacementCommand(_ command: String) -> Bool {
    layoutOfCommand(command) != nil || command == "sticky on" || command == "sticky off"
}

extension ConfigDocument {
    /// The first rule whose only condition is this app
    @MainActor func appRuleIndex(_ app: AppIdentity) -> Int? {
        rules.firstIndex { $0.isAppWideRule && $0.targets(app) }
    }

    /// The rule that's only about this app: by its ID, else the first one by name
    @MainActor private func ownRuleIndexIfAny(_ app: AppIdentity) -> Int? {
        rules.firstIndex { $0.isAppWideRule && $0.appId == app.appId } ?? appRuleIndex(app)
    }

    /// The rule is about apps by name, and other known apps have that name too
    @MainActor func isShared(_ index: Int, _ app: AppIdentity, _ knownApps: [AppIdentity]) -> Bool {
        let rule = rules[index]
        return rule.appId.isEmpty && knownApps.contains { $0.appId != app.appId && rule.targets($0) }
    }

    func scratchpadName(appId: String) -> String? {
        scratchpads.first { $0.scratchpad.appId == appId }?.name
    }

    /// Commands that run for an ordinary window of the app, in order
    @MainActor private func commandsThatRun(_ app: AppIdentity, title: String = "") -> [(index: Int, command: String)] {
        let facts = WindowFacts(appId: app.appId, appName: app.name, title: title, workspace: "")
        let verdicts = ruleVerdicts(rules, facts)
        return rules.indices.filter { verdicts[$0] == .runs }.flatMap { index in rules[index].commands.map { (index, $0) } }
    }

    /// The rules pin a window of the app with this title
    @MainActor func rulesPin(_ app: AppIdentity, title: String) -> Bool {
        rulesPlacement(app, title: title) == .pin
    }

    /// The placement that the rules set for a window of the app with this title. nil: they don't set one
    @MainActor func rulesPlacement(_ app: AppIdentity, title: String) -> Placement? {
        placement(of: commandsThatRun(app, title: title).map(\.command))
    }

    /// The placement that rules about the window title set, e.g. an exception. nil: they don't set one
    @MainActor func titleRulesPlacement(_ app: AppIdentity, title: String) -> Placement? {
        let appRules = Set(commandsThatRun(app).map(\.index))
        return placement(of: commandsThatRun(app, title: title).filter { !appRules.contains($0.index) }.map(\.command))
    }

    /// Commands run in order, like LayoutCommand and StickyCommand
    private func placement(of commands: [String]) -> Placement? {
        commands.reduce(nil) { placement, command in
            switch command {
                case "layout tiling": .tile
                case "layout floating": placement == .pin ? .pin : .float // A pinned window floats already
                case "sticky on": .pin
                case "sticky off": placement == .pin ? .float : placement
                default: placement
            }
        }
    }

    @MainActor func behavior(of app: AppIdentity) -> AppBehavior {
        var result = AppBehavior()
        result.callsFollow = callsFollowApps.contains(app.appId)
        result.otherWindowsTile = tileApps.contains(app.appId)
        let ownRule = ownRuleIndexIfAny(app)
        result.isConfigured = ownRule != nil || hasOtherWindowsSettings(app) || scratchpadName(appId: app.appId) != nil || focusAppKey(for: app) != nil
        if scratchpadName(appId: app.appId) != nil {
            result.layout = .popup
            result.hasOwnLayout = true
            return result
        }
        for (index, command) in commandsThatRun(app) {
            if let layout = layoutOfCommand(command) {
                result.layout = layout
                if index == ownRule { result.hasOwnLayout = true }
                if layout == .tile { result.alwaysSticky = false } // Like LayoutCommand does
            }
            if let workspace = workspaceOfMoveCommand(command) { result.workspace = workspace }
            if command == "sticky on" {
                result.layout = .float // Sticky windows always float, like StickyCommand does
                result.alwaysSticky = true
            }
            if command == "sticky off" { result.alwaysSticky = false }
        }
        return result
    }

    /// The index of the app's own rule. A rule that is shared with other apps (by name) is split off first, so that the
    /// other apps are left as they are
    @MainActor private mutating func ownRuleIndex(_ app: AppIdentity, knownApps: [AppIdentity], create: Bool) -> Int? {
        var rules = rules
        if let index = ownRuleIndexIfAny(app) {
            if !isShared(index, app, knownApps) { return index }
            guard create else { return nil }
            var own = rules[index]
            own.appNameRegexSubstring = ""
            own.appId = app.appId
            // The copy has to win over the shared rule: before it if the shared rule stops the checks, after it otherwise
            let ownIndex = own.checkFurtherCallbacks ? index + 1 : index
            rules.insert(own, at: ownIndex)
            self.rules = rules
            return ownIndex
        }
        guard create else { return nil }
        var rule = WindowRuleDraft()
        rule.appId = app.appId
        // Rules below it still run, e.g. the one for every other app, so that only what's set here changes
        rule.checkFurtherCallbacks = true
        let index = rules.firstIndex(where: \.isEveryWindowRule) ?? rules.count
        rules.insert(rule, at: index)
        self.rules = rules
        return index
    }

    @MainActor private mutating func editOwnRule(_ app: AppIdentity, knownApps: [AppIdentity], _ edit: (inout WindowRuleDraft) -> Void) {
        guard let index = ownRuleIndex(app, knownApps: knownApps, create: true) else { return }
        var rules = rules
        edit(&rules[index])
        if rules[index].commands.isEmpty { rules.remove(at: index) }
        self.rules = rules
    }

    /// nil: like every other app
    @MainActor mutating func setLayout(_ layout: AppBehavior.Layout?, of app: AppIdentity, knownApps: [AppIdentity]) {
        let scratchpad = scratchpadName(appId: app.appId)
        if layout == .popup {
            if scratchpad == nil { makePopup(app) }
            return // Pop-up apps don't use window rules. The app's rule is kept for when it stops being a pop-up
        }
        stopBeingPopup(app)
        if layout == nil && appRuleIndex(app) == nil { return }
        editOwnRule(app, knownApps: knownApps) { rule in
            rule.commands.removeAll { layoutOfCommand($0) != nil }
            switch layout {
                case .float: rule.commands.insert("layout floating", at: 0)
                case .tile:
                    rule.commands.removeAll { $0 == "sticky on" } // Sticky windows can't be tiled
                    rule.commands.insert("layout tiling", at: 0)
                case .popup, nil: break
            }
        }
        if layout != nil { stopLayoutDefaultsAfterOwnRule(app) }
    }

    /// The app's own layout is the last word: rules after it that would only set a default layout for it are skipped.
    /// Only when every later rule that could match some window of the app is such a default, so that nothing else is lost
    @MainActor private mutating func stopLayoutDefaultsAfterOwnRule(_ app: AppIdentity) {
        guard let index = ownRuleIndexIfAny(app), rules[index].checkFurtherCallbacks else { return }
        let later = rules.indices.filter { $0 > index && rules[$0].couldMatchSomeWindow(of: app) }
        if later.allSatisfy({ rules[$0].isEveryWindowRule && rules[$0].commands.allSatisfy(isPlacementCommand) }) {
            var rules = rules
            rules[index].checkFurtherCallbacks = false
            self.rules = rules
        }
    }

    /// nil: windows open on the current workspace
    @MainActor mutating func setWorkspace(_ workspace: String?, of app: AppIdentity, knownApps: [AppIdentity]) {
        if workspace == nil && appRuleIndex(app) == nil { return }
        editOwnRule(app, knownApps: knownApps) { rule in
            let existing = rule.commands.firstIndex { workspaceOfMoveCommand($0) != nil }
            switch (existing, workspace) {
                case (let index?, let workspace?):
                    // Keep flags such as --focus-follows-window
                    let old = workspaceOfMoveCommand(rule.commands[index]) ?? ""
                    let words = rule.commands[index].split(separator: " ").map { $0 == old ? workspace : String($0) }
                    rule.commands[index] = words.joined(separator: " ")
                case (let index?, nil): rule.commands.remove(at: index)
                case (nil, let workspace?): rule.commands.append(moveToWorkspacePrefix + workspace)
                case (nil, nil): break
            }
        }
    }

    /// The placement is written as one change to the app's own rule, so that a rule shared with other apps is split off
    /// only once. Pinned windows open where you are, so pinning drops the app's workspace
    @MainActor mutating func setPlacement(_ placement: Placement, of app: AppIdentity, knownApps: [AppIdentity]) {
        if placement == .popup {
            setLayout(.popup, of: app, knownApps: knownApps)
            return
        }
        stopBeingPopup(app)
        editOwnRule(app, knownApps: knownApps) { rule in
            rule.commands.removeAll(where: isPlacementCommand)
            switch placement {
                case .tile: rule.commands.insert("layout tiling", at: 0)
                case .float: rule.commands.insert("layout floating", at: 0)
                case .pin:
                    rule.commands.removeAll { workspaceOfMoveCommand($0) != nil }
                    rule.commands.insert("layout floating", at: 0)
                    rule.commands.append("sticky on")
                case .popup: break
            }
        }
        stopLayoutDefaultsAfterOwnRule(app)
        // Pinned by a rule that runs before the app's own rule, e.g. one shared with other apps
        if placement == .float && behavior(of: app).alwaysSticky {
            let before = rules
            editOwnRule(app, knownApps: knownApps) { $0.commands.append("sticky off") }
            if behavior(of: app).alwaysSticky { rules = before } // Pinned by a rule after it: the Apps pane shows that
        }
    }

    @MainActor mutating func setAlwaysSticky(_ isOn: Bool, of app: AppIdentity, knownApps: [AppIdentity]) {
        if !isOn && appRuleIndex(app) == nil { return }
        editOwnRule(app, knownApps: knownApps) { rule in
            rule.commands.removeAll { $0 == "sticky on" }
            if isOn { rule.commands.append("sticky on") }
        }
    }

    /// Removes what's only about this app: its own rules, pop-up, jump shortcut, and settings for its other windows.
    /// Rules shared with other apps stay
    @MainActor mutating func resetApp(_ app: AppIdentity, knownApps: [AppIdentity]) {
        if let scratchpad = scratchpadName(appId: app.appId) { removeScratchpad(scratchpad) }
        _ = setFocusAppKey(nil, for: app)
        setOtherWindowsTile(false, of: app)
        setCallsFollow(defaultCallsFollowApps.contains(app.appId), of: app)
        var rules = rules
        rules.removeAll { $0.isAppWideRule && $0.appId == app.appId }
        self.rules = rules
        while let index = appRuleIndex(app), !isShared(index, app, knownApps) {
            var rules = self.rules
            rules.remove(at: index)
            self.rules = rules
        }
    }

    /// The name pattern of a rule about this app and other apps
    @MainActor func sharedRuleName(_ app: AppIdentity, knownApps: [AppIdentity]) -> String? {
        rules.indices.first { rules[$0].isAppWideRule && rules[$0].targets(app) && isShared($0, app, knownApps) }
            .map { rules[$0].appNameRegexSubstring }
    }

    /// Something that Reset to Default would remove
    @MainActor func hasOwnSettings(_ app: AppIdentity, knownApps: [AppIdentity]) -> Bool {
        if scratchpadName(appId: app.appId) != nil || focusAppKey(for: app) != nil || hasOtherWindowsSettings(app) { return true }
        return rules.indices.contains { rules[$0].isAppWideRule && rules[$0].targets(app) && !isShared($0, app, knownApps) }
    }

    /// The app's shortcut stays on its key: for a pop-up it shows and hides it, see setAppShortcutKey
    private mutating func makePopup(_ app: AppIdentity) {
        let name = uniqueScratchpadName(app.name)
        let key = focusAppKey(for: app)
        setScratchpad(name, Scratchpad(appId: app.appId))
        if let key {
            setFocusAppKey(nil, for: app)
            setScratchpadKey(name, key)
        }
    }

    /// The pop-up's shortcut stays on its key and switches to the app
    private mutating func stopBeingPopup(_ app: AppIdentity) {
        guard let name = scratchpadName(appId: app.appId) else { return }
        let key = scratchpadKey(name)
        removeScratchpad(name)
        if let key { setFocusAppKey(key, for: app) }
    }

    private func uniqueScratchpadName(_ appName: String) -> String {
        var base = appName.lowercased().replacing(" ", with: "-").filter { $0.isLetter || $0.isNumber || $0 == "-" }
        if base.isEmpty { base = "app" }
        var name = base
        var counter = 2
        while scratchpads.contains(where: { $0.name == name }) {
            name = "\(base)-\(counter)"
            counter += 1
        }
        return name
    }

    /// Also removes the key bindings that show it
    mutating func removeScratchpad(_ name: String) {
        set(["scratchpad", name], nil)
        for mode in modeNames {
            for binding in bindings(mode: mode) where binding.commands.contains("scratchpad \(name)") {
                removeBinding(mode: mode, key: binding.key)
            }
        }
    }

    // MARK: - Every other app

    /// Layout of apps without a rule of their own
    var everyOtherAppFloats: Bool {
        rules.first(where: \.isEveryWindowRule)?.commands.contains("layout floating") == true
    }

    mutating func setEveryOtherAppFloats(_ floats: Bool) {
        var rules = rules
        if let index = rules.firstIndex(where: \.isEveryWindowRule) {
            rules[index].commands.removeAll { layoutOfCommand($0) != nil }
            if floats { rules[index].commands.insert("layout floating", at: 0) }
            if rules[index].commands.isEmpty { rules.remove(at: index) }
        } else if floats {
            var rule = WindowRuleDraft()
            rule.checkFurtherCallbacks = true
            rule.commands = ["layout floating"]
            rules.append(rule)
        }
        self.rules = rules
    }

    // MARK: - Exceptions and other rules

    @MainActor func exceptionIndices(_ app: AppIdentity) -> [Int] {
        rules.indices.filter { rules[$0].isException(of: app) }
    }

    /// Rules that the Apps pane doesn't show as an app: conditions on commands, workspaces or startup, title rules for
    /// every app, and name rules that match no known app
    @MainActor func otherRuleIndices(knownApps: [AppIdentity]) -> [Int] {
        rules.indices.filter { index in
            let rule = rules[index]
            if rule.isEveryWindowRule { return false }
            if rule.isAppWideRule || rule.isException(ofAnyOf: knownApps) {
                return !rule.appId.isEmpty ? false : !knownApps.contains(where: rule.targets)
            }
            return true
        }
    }

    /// Apps that rules or scratchpads are about. Name rules are resolved with `knownApps`
    @MainActor func configuredApps(knownApps: [AppIdentity]) -> [AppIdentity] {
        var result: [AppIdentity] = []
        func add(_ app: AppIdentity) {
            if !result.contains(where: { $0.appId == app.appId }) { result.append(app) }
        }
        func app(_ appId: String) -> AppIdentity {
            knownApps.first { $0.appId == appId } ?? AppIdentity(appId: appId, name: appId)
        }
        for rule in rules where rule.isAppWideRule || rule.isException(ofAnyOf: knownApps) || (!rule.appId.isEmpty && rule.isTitleRule) {
            if !rule.appId.isEmpty {
                add(app(rule.appId))
            } else {
                for known in knownApps where rule.targets(known) { add(known) }
            }
        }
        for (_, scratchpad) in scratchpads where !scratchpad.appId.isEmpty { add(app(scratchpad.appId)) }
        for binding in bindings(mode: mainModeId) {
            if let query = focusAppQuery(of: binding.commands) {
                add(resolveApp(query: query, knownApps: knownApps))
            }
        }
        for appId in tileApps + callsFollowApps.filter({ !defaultCallsFollowApps.contains($0) }) { add(app(appId)) }
        return result
    }

    // MARK: - App shortcuts (focus-app & scratchpad)

    /// Resolves a `focus-app` query (bundle ID or app name) to a known `AppIdentity` when possible
    func resolveApp(query: String, knownApps: [AppIdentity]) -> AppIdentity {
        if let exact = knownApps.first(where: { $0.appId == query }) { return exact }
        if let ciBundle = knownApps.first(where: { $0.appId.caseInsensitiveCompare(query) == .orderedSame }) { return ciBundle }
        if let byName = knownApps.first(where: { $0.name.caseInsensitiveCompare(query) == .orderedSame }) { return byName }
        return AppIdentity(appId: query, name: query)
    }

    /// The main-mode `focus-app` binding targeting `app`, if any
    func focusAppBinding(for app: AppIdentity, mode: String = mainModeId) -> KeyBindingDraft? {
        bindings(mode: mode).first { binding in
            guard let query = focusAppQuery(of: binding.commands) else { return false }
            return matchesFocusAppQuery(query, bundleId: app.appId, name: app.name)
        }
    }

    /// The main-mode `focus-app` shortcut key for `app`
    func focusAppKey(for app: AppIdentity) -> String? {
        focusAppBinding(for: app)?.key
    }

    /// Active app shortcut: `scratchpad` key if the app is a Pop-up, otherwise `focus-app` key
    func appShortcutKey(for app: AppIdentity) -> String? {
        if let name = scratchpadName(appId: app.appId) { return scratchpadKey(name) ?? focusAppKey(for: app) }
        return focusAppKey(for: app)
    }

    /// Existing binding in `mode` that already uses `key`, ignoring `ignoringKey`
    func bindingConflict(for key: String, mode: String = mainModeId, ignoringKey: String? = nil) -> KeyBindingDraft? {
        bindings(mode: mode).first { $0.key == key && $0.key != ignoringKey }
    }

    /// Assigns or clears (`nil` / empty) the main-mode `focus-app` shortcut for `app`. Returns a conflict message if blocked
    @discardableResult
    mutating func setFocusAppKey(_ key: String?, for app: AppIdentity, replaceConflict: Bool = false) -> String? {
        let oldKey = focusAppKey(for: app)
        guard let key, !key.isEmpty else {
            if let oldKey { removeBinding(mode: mainModeId, key: oldKey) }
            return nil
        }
        if key == oldKey { return nil }
        if let existing = bindingConflict(for: key, ignoringKey: oldKey) {
            if !replaceConflict {
                return "\(prettyKey(key)) is already used for: \(existing.commands.joined(separator: ", "))"
            }
            removeBinding(mode: mainModeId, key: key)
        }
        if let oldKey { removeBinding(mode: mainModeId, key: oldKey) }
        setBinding(mode: mainModeId, key: key, commands: [formatFocusAppCommand(appId: app.appId)])
        return nil
    }

    /// The main-mode shortcut that shows the scratchpad
    func scratchpadKey(_ name: String) -> String? {
        bindings(mode: mainModeId).first { $0.commands == ["scratchpad \(name)"] }?.key
    }

    /// Assigns or clears the main-mode scratchpad shortcut. Returns a conflict message if blocked
    @discardableResult
    mutating func setScratchpadKey(_ name: String, _ key: String?, replaceConflict: Bool = false) -> String? {
        let oldKey = scratchpadKey(name)
        guard let key, !key.isEmpty else {
            if let oldKey { removeBinding(mode: mainModeId, key: oldKey) }
            return nil
        }
        if key == oldKey { return nil }
        if let existing = bindingConflict(for: key, ignoringKey: oldKey), existing.commands != ["scratchpad \(name)"] {
            if !replaceConflict {
                return "\(prettyKey(key)) is already used for: \(existing.commands.joined(separator: ", "))"
            }
            removeBinding(mode: mainModeId, key: key)
        }
        if let oldKey { removeBinding(mode: mainModeId, key: oldKey) }
        setBinding(mode: mainModeId, key: key, commands: ["scratchpad \(name)"])
        return nil
    }

    /// Assigns or clears the appropriate shortcut (`scratchpad` for Pop-up apps, `focus-app` otherwise)
    @discardableResult
    mutating func setAppShortcutKey(_ key: String?, for app: AppIdentity, replaceConflict: Bool = false) -> String? {
        if let name = scratchpadName(appId: app.appId) {
            let result = setScratchpadKey(name, key, replaceConflict: replaceConflict)
            if result == nil, let stray = focusAppKey(for: app) {
                removeBinding(mode: mainModeId, key: stray)
            }
            return result
        }
        return setFocusAppKey(key, for: app, replaceConflict: replaceConflict)
    }

    // MARK: - Other windows

    /// Apps whose other windows tile like the main window. See: ExtraWindowsConfig
    var tileApps: [String] { appList("tile-apps") ?? [] }

    /// Apps whose call windows follow the user. Teams and Zoom, unless the config says otherwise
    var callsFollowApps: [String] { appList("calls-follow-apps") ?? defaultCallsFollowApps }

    /// Global convenience toggle: true when at least one calling app auto-pins its meeting/call windows
    var isCallsFollowEnabled: Bool { !callsFollowApps.isEmpty }

    mutating func setCallsFollowEnabled(_ isOn: Bool) {
        if isOn {
            if callsFollowApps.isEmpty { set(["extra-windows", "calls-follow-apps"], nil) } // Restores defaults (Teams & Zoom)
        } else {
            set(["extra-windows", "calls-follow-apps"], .array([]))
        }
    }

    mutating func setOtherWindowsTile(_ isOn: Bool, of app: AppIdentity) {
        setAppList("tile-apps", tileApps, app.appId, isOn, default: [])
    }

    mutating func setCallsFollow(_ isOn: Bool, of app: AppIdentity) {
        setAppList("calls-follow-apps", callsFollowApps, app.appId, isOn, default: defaultCallsFollowApps)
    }

    /// Different from the defaults
    private func hasOtherWindowsSettings(_ app: AppIdentity) -> Bool {
        tileApps.contains(app.appId) || callsFollowApps.contains(app.appId) != defaultCallsFollowApps.contains(app.appId)
    }

    private func appList(_ key: String) -> [String]? {
        get(["extra-windows", key])?.asArrayOrNil?.compactMap(\.asStringOrNil)
    }

    private mutating func setAppList(_ key: String, _ list: [String], _ appId: String, _ isOn: Bool, default: [String]) {
        var list = list.filter { $0 != appId }
        if isOn { list.append(appId) }
        // Left out while it's the default, like a key that was never set
        set(["extra-windows", key], Set(list) == Set(`default`) ? nil : .array(list.map { .string($0) }))
    }
}

extension WindowRuleDraft {
    /// The rule may match a window of the app, depending on its title, workspace or a command
    @MainActor fileprivate func couldMatchSomeWindow(of app: AppIdentity) -> Bool {
        if commandCondition != nil { return true }
        if !appId.isEmpty && appId != app.appId { return false }
        if !appNameRegexSubstring.isEmpty {
            guard let regex = CaseInsensitiveRegex.new(appNameRegexSubstring).getIgnoringErrorsOrNil() else { return true }
            return app.name.contains(caseInsensitiveRegex: regex)
        }
        return true
    }

    fileprivate var isTitleRule: Bool {
        commandCondition == nil && !windowTitleRegexSubstring.isEmpty && workspace.isEmpty && duringAeroSpaceStartup == nil
    }

    @MainActor fileprivate func isException(ofAnyOf apps: [AppIdentity]) -> Bool {
        isTitleRule && (appId.isEmpty != appNameRegexSubstring.isEmpty) && (!appId.isEmpty || apps.contains(where: targets))
    }
}
