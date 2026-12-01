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
    /// The file on disk couldn't be read or parsed. Until it's fixed in Raw TOML, nothing can be saved,
    /// so that the file isn't replaced with an empty draft
    @Published private(set) var loadProblem: String? = nil
    @Published private(set) var diskText: String = ""
    @Published private(set) var statusMessage: String? = nil
    @Published private(set) var isSaving = false
    @Published private(set) var liveWindows: [LiveWindow] = []
    @Published private(set) var desks: [RememberedDesk] = []
    @Published private(set) var monitorNames: [String] = []
    @Published private(set) var runningApps: [(name: String, appId: String)] = []
    @Published private(set) var existingWorkspaceNames: [String] = []
    /// The rule to show in the App Rules section
    @Published var selectedRuleIndex: Int? = nil
    /// While a key recorder is active, AeroSpace's own hotkeys are off, so that they can be recorded
    @Published private(set) var isRecordingKey = false

    /// Text of the Raw TOML section. It replaces the draft once it's valid TOML. See: editRawToml
    @Published private(set) var rawText: String = ""
    @Published private(set) var rawErrors: [String] = []
    private var rawEditIsPending = false
    private var rawEditJob: Task<(), any Error>? = nil

    /// Border and gaps of the config that's in effect, without the live preview of the draft
    private var committedAppearance: (border: FocusedBorderConfig, gaps: Gaps)? = nil

    var isDirty: Bool { doc != savedDoc || rawEditIsPending || !rawErrors.isEmpty }
    var allErrors: [String] { rawErrors + errors }
    var canSave: Bool { isDirty && allErrors.isEmpty && loadProblem == nil && !isSaving }

    /// Existing workspaces and the ones mentioned in the draft
    var workspaceNames: [String] {
        let mentioned = doc.workspaceAssignments.map(\.workspace) + doc.strings("persistent-workspaces")
        return Set(existingWorkspaceNames + mentioned).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private init() {}

    /// The file that Settings edits. A symlinked config is edited in place, so the link stays intact
    var fileUrl: URL {
        configUrl == defaultConfigUrl
            ? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/aerospace/aerospace.toml")
            : configUrl
    }

    func loadFromDisk() {
        let url = fileUrl
        let text: String
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                text = try String(contentsOf: url, encoding: .utf8)
            } catch {
                setLoadProblem("Can't read \(url.path): \(error.localizedDescription)", diskText: "")
                return
            }
        } else {
            // No custom config yet. Start from the bundled default config, the one that's in effect
            text = (try? String(contentsOf: defaultConfigUrl, encoding: .utf8)) ?? ""
        }
        var parseErrors: [ConfigParseDiagnostic] = []
        let root = parseToml(text, &parseErrors)
        if !parseErrors.isEmpty {
            setLoadProblem(
                "The config file has a TOML syntax error. Fix it in Raw TOML, nothing can be saved until then:\n" +
                    parseErrors.lazy.map { $0.description(.error) }.joined(separator: "\n"),
                diskText: text,
            )
            return
        }
        loadProblem = nil
        diskText = text
        captureCommittedAppearance()
        savedDoc = ConfigDocument(root: root)
        doc = savedDoc
        resetRawText()
        validate()
        refreshEnvironment()
    }

    private func setLoadProblem(_ problem: String, diskText: String) {
        loadProblem = problem
        self.diskText = diskText
        savedDoc = ConfigDocument()
        doc = savedDoc
        captureCommittedAppearance()
        resetRawText()
        section = .toml
        refreshEnvironment()
    }

    /// Loads the file again unless there are unsaved changes. Picks up edits made in a text editor
    func reloadIfUnchanged() {
        if !isDirty && !isSaving { loadFromDisk() } else { refreshEnvironment() }
    }

    func revert() {
        cancelRawEdit()
        doc = savedDoc
        resetRawText()
        restoreCommittedAppearance()
        statusMessage = "Reverted unsaved changes"
    }

    private func validate() {
        clampSelection()
        let result = parseConfig(doc.toml)
        errors = result.errors.map { $0.description(.error) } + blankCommandPaths(doc.root).map { "[ERROR] \($0): Empty command" }
        warnings = result.warnings.map { $0.description(.warning) }
        if loadProblem != nil { return }
        if errors.isEmpty {
            applyPreview(result.config)
        }
    }

    private func clampSelection() {
        if let index = selectedRuleIndex, !doc.rules.indices.contains(index) {
            selectedRuleIndex = nil
        }
    }

    // MARK: - Live preview of border and gaps

    /// Called after the config is loaded from disk, by Settings or by anything else
    func onConfigReloaded() {
        if isUnitTest { return }
        captureCommittedAppearance()
        if isDirty && errors.isEmpty && loadProblem == nil {
            applyPreview(parseConfig(doc.toml).config)
        }
    }

    private func captureCommittedAppearance() {
        committedAppearance = (config.focusedBorder, config.gaps)
    }

    private func restoreCommittedAppearance() {
        guard let committedAppearance else { return }
        setAppearance(committedAppearance.border, committedAppearance.gaps)
    }

    private func applyPreview(_ draft: Config) {
        setAppearance(draft.focusedBorder, draft.gaps)
    }

    private func setAppearance(_ border: FocusedBorderConfig, _ gaps: Gaps) {
        if isUnitTest || (config.focusedBorder == border && config.gaps == gaps) { return }
        config.focusedBorder = border
        config.gaps = gaps
        scheduleCancellableCompleteRefreshSession(.menuBarButton)
    }

    // MARK: - Saving

    func save() async {
        flushRawEdit()
        guard canSave else { return }
        isSaving = true
        defer { isSaving = false }
        // Edits made while saving stay unsaved
        let snapshot = doc
        let text = snapshot.toml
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
        diskText = text
        savedDoc = snapshot
        let result: ReloadConfigResult? = if let token: RunSessionGuard = .isServerEnabled {
            try? await runLightSession(.menuBarButton, token) { await reloadConfig_nonCancellable() }
        } else {
            await reloadConfig_nonCancellable()
        }
        statusMessage = result?.isOk == false ? "Saved, but AeroSpace reported problems" : "Saved and applied"
    }

    // MARK: - Backups

    private var backupDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/state/aerospace/config-backups")
    }

    private func backUp(_ text: String) throws {
        try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss.SSS"
        let stamp = formatter.string(from: Date())
        var url = backupDir.appending(path: "aerospace-\(stamp).toml")
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = backupDir.appending(path: "aerospace-\(stamp)-\(counter).toml")
            counter += 1
        }
        try text.write(to: url, atomically: true, encoding: .utf8)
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
            cancelRawEdit()
            doc = ConfigDocument(root: root)
            resetRawText()
            if loadProblem != nil { loadProblem = nil }
            statusMessage = "Loaded \(url.lastPathComponent). Save to use it"
        }
    }

    func revealConfigFile() {
        NSWorkspace.shared.activateFileViewerSelecting([fileUrl])
    }

    // MARK: - Raw TOML

    func editRawToml(_ text: String) {
        if text == rawText { return }
        rawText = text
        rawEditIsPending = true
        rawEditJob?.cancel()
        rawEditJob = Task.startUnstructured { @MainActor in
            try await Task.sleep(for: .milliseconds(400))
            self.flushRawEdit()
        }
    }

    /// Applies a pending Raw TOML edit right away, e.g. before saving or closing the window
    func flushRawEdit() {
        guard rawEditIsPending else { return }
        rawEditJob?.cancel()
        rawEditIsPending = false
        var parseErrors: [ConfigParseDiagnostic] = []
        let root = parseToml(rawText, &parseErrors)
        rawErrors = parseErrors.map { $0.description(.error) }
        if rawErrors.isEmpty {
            if loadProblem != nil { loadProblem = nil }
            doc = ConfigDocument(root: root)
        }
    }

    /// Shows the draft in Raw TOML, unless the text there has unapplied edits
    func showDraftInRawToml() {
        if !rawEditIsPending && rawErrors.isEmpty { resetRawText() }
    }

    func tidyUpRawToml() {
        flushRawEdit()
        if rawErrors.isEmpty { rawText = doc.toml }
    }

    private func cancelRawEdit() {
        rawEditJob?.cancel()
        rawEditIsPending = false
        rawErrors = []
    }

    private func resetRawText() {
        rawText = loadProblem != nil ? diskText : doc.toml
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

    /// Every recorder that begins must end. Hotkeys come back when the last one ends
    func beginRecordingKey() {
        hotkeySuspensions += 1
        isRecordingKey = true
        resetHotKeys()
    }

    func endRecordingKey() {
        hotkeySuspensions = max(hotkeySuspensions - 1, 0)
        isRecordingKey = hotkeySuspensions > 0
        if !isRecordingKey {
            Task.startUnstructured { await activateMode_nonCancellable(activeMode) }
        }
    }

    /// Key notations of the draft's keyboard layout, for the key recorder
    var keyNotations: [String: Key] {
        parseConfig(doc.toml).config.keyMapping.resolve()
    }
}

/// Command rows that weren't filled in. The config parser accepts them as "do nothing", which is rarely what's meant.
/// A single empty command is allowed outside of key bindings and rules, e.g. `on-mode-changed = ''`
func blankCommandPaths(_ root: OrderedJson.JsonDict) -> [String] {
    func isBlank(_ json: OrderedJson) -> Bool { json.asStringOrNil?.trimmingCharacters(in: .whitespaces).isEmpty == true }
    func blankRows(_ value: OrderedJson?, _ path: String, singleMustBeFilled: Bool) -> [String] {
        switch value {
            case let value? where isBlank(value): singleMustBeFilled ? [path] : []
            case .array(let array): array.indices.filter { isBlank(array[$0]) }.map { "\(path)[\($0)]" }
            default: []
        }
    }
    var result: [String] = []
    for key in ["after-startup-command", "on-focus-changed", "on-focused-monitor-changed", "on-mode-changed"] {
        result += blankRows(root[key], key, singleMustBeFilled: false)
    }
    for (mode, raw) in root["mode"]?.asDictOrNil ?? [:] {
        for (key, value) in raw.asDictOrNil?["binding"]?.asDictOrNil ?? [:] {
            result += blankRows(value, "mode.\(mode).binding.\(key)", singleMustBeFilled: true)
        }
    }
    for (index, rule) in (root["on-window-detected"]?.asArrayOrNil ?? []).enumerated() {
        result += blankRows(rule.asDictOrNil?["run"], "on-window-detected[\(index)].run", singleMustBeFilled: true)
    }
    return result.sorted()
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
