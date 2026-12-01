import AppKit
import Common
import HotKey

enum SettingsSection: String, CaseIterable, Identifiable {
    case windows, rules, bindings, workspaces, scratchpads, appearance, general, toml

    var id: String { rawValue }

    var title: String {
        switch self {
            case .windows: "Windows"
            case .rules: "App Rules"
            case .bindings: "Key Bindings"
            case .workspaces: "Workspaces & Monitors"
            case .scratchpads: "Scratchpads"
            case .appearance: "Border & Gaps"
            case .general: "General"
            case .toml: "Raw TOML"
        }
    }

    var systemImage: String {
        switch self {
            case .windows: "macwindow.on.rectangle"
            case .rules: "list.bullet.rectangle"
            case .bindings: "keyboard"
            case .workspaces: "display.2"
            case .scratchpads: "rectangle.on.rectangle.angled"
            case .appearance: "paintbrush"
            case .general: "gearshape"
            case .toml: "doc.plaintext"
        }
    }
}

struct LiveWindow: Identifiable, Equatable {
    let id: OpaqueWindowId
    let appName: String
    let appId: String
    let title: String
    let workspace: String
    let state: String
    let isFloating: Bool
    let isSticky: Bool
    let isScratchpad: Bool
    let isFocused: Bool

    var facts: WindowFacts { WindowFacts(appId: appId, appName: appName, title: title, workspace: workspace) }
}

/// State of the Settings window. The draft config is `doc`, the file on disk is `savedDoc`
@MainActor
final class SettingsModel: ObservableObject {
    static let shared = SettingsModel()

    @Published var doc = ConfigDocument() {
        didSet { if doc != oldValue { validate() } }
    }
    @Published private(set) var savedDoc = ConfigDocument()
    @Published var section: SettingsSection = .windows
    @Published private(set) var errors: [String] = []
    @Published private(set) var warnings: [String] = []
    /// The file on disk couldn't be read or parsed. The Raw TOML section shows its text, so that it can be fixed
    @Published private(set) var loadProblem: String? = nil
    @Published private(set) var diskText: String = ""
    @Published private(set) var statusMessage: String? = nil
    @Published private(set) var liveWindows: [LiveWindow] = []
    @Published private(set) var desks: [RememberedDesk] = []
    @Published private(set) var monitorNames: [String] = []
    @Published private(set) var runningApps: [(name: String, appId: String)] = []
    @Published private(set) var existingWorkspaceNames: [String] = []
    /// The rule to show in the App Rules section
    @Published var selectedRuleIndex: Int? = nil
    /// While a key recorder is active, AeroSpace's own hotkeys are off, so that they can be recorded
    @Published private(set) var isRecordingKey = false

    var isDirty: Bool { doc != savedDoc }

    /// Existing workspaces and the ones mentioned in the draft
    var workspaceNames: [String] {
        let mentioned = doc.workspaceAssignments.map(\.workspace) + doc.strings("persistent-workspaces")
        return Set(existingWorkspaceNames + mentioned).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
    var canSave: Bool { isDirty && errors.isEmpty }

    private init() {}

    /// The file that Settings edits. A symlinked config is edited in place, so the link stays intact
    var fileUrl: URL {
        configUrl == defaultConfigUrl
            ? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/aerospace/aerospace.toml")
            : configUrl
    }

    func loadFromDisk() {
        let url = fileUrl
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        diskText = text
        var parseErrors: [ConfigParseDiagnostic] = []
        let root = parseToml(text, &parseErrors)
        if parseErrors.isEmpty || text.isEmpty {
            loadProblem = nil
            savedDoc = ConfigDocument(root: root)
            doc = savedDoc
        } else {
            loadProblem = "The config file has a TOML syntax error. Fix it in Raw TOML:\n" +
                parseErrors.lazy.map { $0.description(.error) }.joined(separator: "\n")
            savedDoc = ConfigDocument()
            doc = savedDoc
            section = .toml
        }
        validate()
        refreshEnvironment()
    }

    /// Loads the file again unless there are unsaved changes. Picks up edits made in a text editor
    func reloadIfUnchanged() {
        if !isDirty { loadFromDisk() } else { refreshEnvironment() }
    }

    func revert() {
        doc = savedDoc
        applyPreview(force: true)
        statusMessage = "Reverted unsaved changes"
    }

    private func validate() {
        let result = parseConfig(doc.toml)
        errors = result.errors.map { $0.description(.error) } + blankValuePaths(.dict(doc.root), []).map { "[ERROR] \($0): Empty value" }
        warnings = result.warnings.map { $0.description(.warning) }
        if errors.isEmpty && loadProblem == nil {
            applyPreview(result.config)
        }
    }

    /// Border and gaps follow the draft right away. Everything else applies on save
    private func applyPreview(_ draft: Config? = nil, force: Bool = false) {
        if isUnitTest { return }
        let source = draft ?? parseConfig(savedDoc.toml).config
        if !force && config.focusedBorder == source.focusedBorder && config.gaps == source.gaps { return }
        config.focusedBorder = source.focusedBorder
        config.gaps = source.gaps
        scheduleCancellableCompleteRefreshSession(.menuBarButton)
    }

    func save() async {
        guard canSave else { return }
        let text = doc.toml
        do {
            let target = fileUrl.resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let previous = try? String(contentsOf: target, encoding: .utf8), previous != text {
                try backUp(previous)
            }
            try text.write(to: target, atomically: true, encoding: .utf8)
        } catch {
            statusMessage = "Couldn't save: \(error.localizedDescription)"
            return
        }
        let result: ReloadConfigResult? = if let token: RunSessionGuard = .isServerEnabled {
            try? await runLightSession(.menuBarButton, token) { await reloadConfig_nonCancellable() }
        } else {
            await reloadConfig_nonCancellable()
        }
        loadProblem = nil
        diskText = text
        savedDoc = doc
        statusMessage = result?.isOk == false ? "Saved, but AeroSpace reported problems" : "Saved and applied"
    }

    // MARK: - Backups

    private var backupDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/state/aerospace/config-backups")
    }

    private func backUp(_ text: String) throws {
        try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        try text.write(to: backupDir.appending(path: "aerospace-\(formatter.string(from: Date())).toml"), atomically: true, encoding: .utf8)
        for old in backups.dropFirst(50) { try? FileManager.default.removeItem(at: old) }
    }

    /// Newest first
    var backups: [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: backupDir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "toml" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// Loads a backup into the draft. It's saved only when the user saves
    func loadBackup(_ url: URL) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        var parseErrors: [ConfigParseDiagnostic] = []
        let root = parseToml(text, &parseErrors)
        if parseErrors.isEmpty {
            doc = ConfigDocument(root: root)
            statusMessage = "Loaded \(url.lastPathComponent). Save to use it"
        }
    }

    func revealConfigFile() {
        NSWorkspace.shared.activateFileViewerSelecting([fileUrl])
    }

    // MARK: - Raw TOML

    /// Returns the TOML syntax errors, if any. Valid text replaces the draft
    func applyRawToml(_ text: String) -> [String] {
        var parseErrors: [ConfigParseDiagnostic] = []
        let root = parseToml(text, &parseErrors)
        if !parseErrors.isEmpty { return parseErrors.map { $0.description(.error) } }
        doc = ConfigDocument(root: root)
        if loadProblem != nil { loadProblem = nil }
        return []
    }

    // MARK: - Live state

    func refreshEnvironment() {
        desks = rememberedDesks()
        existingWorkspaceNames = Workspace.all.map(\.name)
        monitorNames = globalSortedMonitorInfos.map(\.name)
        runningApps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app in app.bundleIdentifier.map { (app.localizedName ?? $0, $0) } }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        Task.startUnstructured { await self.refreshWindows() }
    }

    func refreshWindows() async {
        let focused = globalFocus.windowOrNil?.windowId
        var result: [LiveWindow] = []
        for window in MacWindow.allWindows where window.lifeStatus == .alive {
            let state: String = switch window.windowParentCases {
                case .tilingContainer: "Tiled"
                case .floatingWindowsContainer: "Floating"
                case .macosHiddenAppsWindowsContainer: "App hidden"
                case .macosMinimizedWindowsContainer: "Minimized"
                case .macosFullscreenWindowsContainer: "Fullscreen"
                case .macosPopupWindowsContainer: "Popup"
                case nil: "Unknown"
            }
            if state == "Popup" { continue }
            result.append(LiveWindow(
                id: window.windowId,
                appName: window.app.name ?? "?",
                appId: window.app.rawAppBundleId ?? "",
                title: (try? await window.getTitle(.nonCancellable)) ?? "",
                workspace: window.nodeWorkspace?.name ?? "",
                state: state,
                isFloating: window.isFloating,
                isSticky: window.isSticky,
                isScratchpad: window.scratchpad != nil,
                isFocused: window.windowId == focused,
            ))
        }
        liveWindows = result.sorted { ($0.workspace, $0.appName, $0.title) < ($1.workspace, $1.appName, $1.title) }
    }

    func forget(desk: RememberedDesk) {
        forgetDesk(desk.key)
        desks = rememberedDesks()
    }

    /// Runs an AeroSpace command, e.g. from the Windows section. Returns an error message
    @discardableResult
    func run(_ command: String, windowId: OpaqueWindowId? = nil) async -> String? {
        guard let token: RunSessionGuard = .isServerEnabled else { return "AeroSpace is disabled" }
        guard let shell = parseCommand(command, allowExecAndForget: true, allowEval: false).cmdOrNil else {
            return "Can't parse '\(command)'"
        }
        let result = try? await runLightSession(.menuBarButton, token) {
            var env = CmdEnv.defaultEnv
            if let windowId { env = env.withWindowId(windowId) }
            return await shell.run(env, .emptyStdin)
        }
        await refreshWindows()
        guard let result else { return "Command was cancelled" }
        return result.exitCode.rawValue == 0 ? nil : (result.stderr + result.stdout).joined(separator: "\n")
    }

    // MARK: - Key recording

    func setRecordingKey(_ recording: Bool) {
        if recording == isRecordingKey { return }
        isRecordingKey = recording
        if recording {
            resetHotKeys()
        } else {
            Task.startUnstructured { await activateMode_nonCancellable(activeMode) }
        }
    }

    /// Key notations of the draft's keyboard layout, for the key recorder
    var keyNotations: [String: Key] {
        parseConfig(doc.toml).config.keyMapping.resolve()
    }
}

/// Blank strings are always a mistake in the config, e.g. a command row that wasn't filled in
func blankValuePaths(_ json: OrderedJson, _ path: [String]) -> [String] {
    switch json {
        case .string(let string): string.trimmingCharacters(in: .whitespaces).isEmpty ? [path.joined(separator: ".")] : []
        case .array(let array): array.enumerated().flatMap { blankValuePaths($1, path.dropLast() + ["\(path.last ?? "")[\($0)]"]) }
        case .dict(let dict): dict.flatMap { blankValuePaths($1, path + [$0]) }
        case .int, .bool, .null: []
    }
}

/// What's known about a window when deciding which rules match
struct WindowFacts: Equatable {
    var appId: String
    var appName: String
    var title: String
    var workspace: String
}

enum RuleVerdict: Equatable {
    /// The rule matches and runs
    case runs
    /// The rule matches, but an earlier matching rule stops the checks
    case shadowed
    case noMatch
    /// The rule's condition is a command, it can't be checked without running it
    case unknown
}

extension WindowRuleDraft {
    /// nil if it can't be decided
    @MainActor func matches(_ facts: WindowFacts) -> Bool? {
        if commandCondition != nil { return nil }
        if duringAeroSpaceStartup == true { return false }
        if !appId.isEmpty && appId != facts.appId { return false }
        if !workspace.isEmpty && workspace != facts.workspace { return false }
        for (pattern, value) in [(appNameRegexSubstring, facts.appName), (windowTitleRegexSubstring, facts.title)] where !pattern.isEmpty {
            guard let regex = CaseInsensitiveRegex.new(pattern).getIgnoringErrorsOrNil() else { return nil }
            if !value.contains(caseInsensitiveRegex: regex) { return false }
        }
        return true
    }
}

/// Which rules would run for a new window with these facts. Mirrors `tryOnWindowDetected`
@MainActor func ruleVerdicts(_ rules: [WindowRuleDraft], _ facts: WindowFacts) -> [RuleVerdict] {
    var stopped = false
    return rules.map { rule in
        switch rule.matches(facts) {
            case false: return .noMatch
            case nil: return .unknown
            case true:
                if stopped { return .shadowed }
                if !rule.checkFurtherCallbacks { stopped = true }
                return .runs
        }
    }
}
