import AppKit
import Common
import HotKey

enum SettingsSection: String, CaseIterable, Identifiable {
    case apps, shortcuts, automations, layout, workspaces, look, general

    var id: String { rawValue }

    var title: String {
        switch self {
            case .apps: "Apps"
            case .shortcuts: "Shortcuts"
            case .automations: "Automations"
            case .layout: "Layout & Focus"
            case .workspaces: "Displays"
            case .look: "Appearance"
            case .general: "General"
        }
    }

    var systemImage: String {
        switch self {
            case .apps: "square.grid.2x2"
            case .shortcuts: "command"
            case .automations: "bolt"
            case .layout: "rectangle.split.2x1"
            case .workspaces: "display.2"
            case .look: "paintbrush"
            case .general: "gearshape"
        }
    }
}

/// A connected display, for the Workspaces pane
struct DisplayInfo: Identifiable, Equatable {
    let id: String
    let name: String
    /// Top-left origin, like the rest of AeroSpace
    let frame: CGRect
    let isMain: Bool

    var isBuiltIn: Bool { name.localizedCaseInsensitiveContains("built-in") }
}

/// A workspace, for the Workspaces pane
struct WorkspaceInfo: Identifiable, Equatable {
    let name: String
    /// nil if the workspace doesn't exist yet
    let displayId: String?
    let isVisible: Bool
    let isFocused: Bool
    /// One entry per app, in the order of their windows
    let appIds: [String]

    var id: String { name }
}

enum SaveState: Equatable {
    case saved
    case pending
    /// The draft has errors, so it isn't saved
    case invalid
    case failed(String)
}

/// State of the Settings window and of anything else that edits the config, like the window panel.
/// `doc` is the config being edited. Valid changes are saved and applied automatically, a moment after they're made
@MainActor
final class SettingsModel: ObservableObject {
    static let shared = SettingsModel()

    @Published var doc = ConfigDocument() {
        didSet { if doc != oldValue { docDidChange(from: oldValue) } }
    }
    @Published private(set) var savedDoc = ConfigDocument()
    @Published var section: SettingsSection = .apps
    @Published var automationTab: AutomationTab = .events
    @Published var layoutTab: LayoutTab = .layout
    @Published var appearanceTab: AppearanceTab = .spacing
    @Published var highlightedAppId: String? = nil
    @Published var isShowingConfigEditor = false
    @Published var loginItemProblem: String? = nil
    @Published private(set) var errors: [String] = []
    @Published private(set) var warnings: [String] = []
    /// The file on disk couldn't be read or parsed. Until it's fixed in the config editor, nothing is saved,
    /// so that the file isn't replaced with an empty config
    @Published private(set) var loadProblem: String? = nil
    @Published private(set) var diskText: String = ""
    @Published private(set) var saveState: SaveState = .saved
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    @Published private(set) var desks: [RememberedDesk] = []
    @Published private(set) var displays: [DisplayInfo] = []
    @Published private(set) var workspaces: [WorkspaceInfo] = []
    @Published private(set) var runningAppIds: Set<String> = []
    @Published private(set) var windowCounts: [String: Int] = [:]
    /// Installed and running apps
    @Published private(set) var knownApps: [AppIdentity] = []
    private var installedApps: [AppIdentity]?
    private var appScan: Task<Void, Never>?
    var isLoadingApps: Bool { installedApps == nil }
    /// While a key recorder is active, AeroSpace's own hotkeys are off, so that they can be recorded
    @Published private(set) var isRecordingKey = false

    /// Text of the config editor. It replaces `doc` once it's valid TOML. See: editRawToml
    @Published private(set) var rawText: String = ""
    @Published private(set) var rawErrors: [String] = []
    private var rawEditIsPending = false
    private var rawEditJob: Task<(), any Error>? = nil

    private var isLoaded = false
    private var isReplacingDoc = false
    private var saveJob: Task<(), any Error>? = nil
    private var isSaving = false
    private var pendingPopupSizes: [String: (url: URL, before: Scratchpad, after: Scratchpad)] = [:]
    /// The file is backed up before the first save after it's loaded
    private var isBackedUp = false

    private var undoStack: [ConfigDocument] = []
    private var redoStack: [ConfigDocument] = []
    private var lastEditTime: Date = .distantPast

    /// Border and gaps of the config that's in effect, without the live preview of the draft
    private var committedAppearance: (border: FocusedBorderConfig, gaps: Gaps)? = nil
    private var iconCache: [String: NSImage] = [:]

    var allErrors: [String] { rawErrors + errors }

    private let backupDir: URL

    init(backupDir: URL = appStateDir.appending(path: "config-backups")) {
        self.backupDir = backupDir
    }

    /// The file that Settings edits. A symlinked config is edited in place, so the link stays intact
    var fileUrl: URL {
        configUrl == defaultConfigUrl ? defaultUserConfigUrl : configUrl
    }

    // MARK: - Loading

    private func loadFromDisk() {
        saveJob?.cancel()
        cancelRawEdit()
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
                "The config file has a TOML syntax error. Fix it in the config editor. Nothing is saved until then:\n" +
                    parseErrors.lazy.map { $0.description(.error) }.joined(separator: "\n"),
                diskText: text,
            )
            return
        }
        loadProblem = nil
        diskText = text
        captureCommittedAppearance()
        replaceDoc(ConfigDocument(root: root))
    }

    private func setLoadProblem(_ problem: String, diskText: String) {
        loadProblem = problem
        self.diskText = diskText
        captureCommittedAppearance()
        replaceDoc(ConfigDocument())
        isShowingConfigEditor = true
    }

    /// A new starting point: the history is cleared and nothing is saved
    private func replaceDoc(_ newDoc: ConfigDocument) {
        isReplacingDoc = true
        savedDoc = newDoc
        doc = newDoc
        isReplacingDoc = false
        isLoaded = true
        isBackedUp = false
        undoStack = []
        redoStack = []
        updateHistoryState()
        validate()
        saveState = errors.isEmpty ? .saved : .invalid
        resetRawText()
    }

    /// Picks up edits made in a text editor, unless there are unsaved changes
    func reloadIfFileChanged() {
        reloadDocumentIfChanged()
        refreshEnvironment()
    }

    /// Only the Settings UI needs the list of installed apps, running apps, displays and workspaces.
    private func reloadDocumentIfChanged() {
        // Unsaved changes, even invalid ones, aren't thrown away
        if saveState == .pending || isSaving || rawEditIsPending || !rawErrors.isEmpty || doc != savedDoc { return }
        if !isLoaded { return loadFromDisk() }
        let url = FileManager.default.fileExists(atPath: fileUrl.path) ? fileUrl : defaultConfigUrl
        if (try? String(contentsOf: url, encoding: .utf8)) != diskText { loadFromDisk() }
    }

    // MARK: - Editing

    /// The file is exactly what Settings writes for it, and Settings has no changes of its own to save, so saving loses
    /// nothing: the file has no layout or comments of its own to keep. Changes that the user didn't make in Settings or the
    /// window panel are only saved to such a file
    private func isFileWrittenBySettings() -> Bool {
        reloadDocumentIfChanged()
        guard loadProblem == nil, doc == savedDoc, saveState == .saved, !isSaving, !rawEditIsPending, rawErrors.isEmpty,
              let text = try? String(contentsOf: fileUrl, encoding: .utf8)
        else { return false }
        return text == diskText && text == savedDoc.toml
    }

    /// The next summon already knows the size. Give macOS time to focus and draw the incoming window
    /// before reading, validating or backing up the file. Several pop-ups can be hidden in one session.
    func schedulePopupSizeSave(_ name: String, from previous: Scratchpad, to resized: Scratchpad) {
        if pendingPopupSizes.isEmpty && !isUnitTest {
            Task.startUnstructured { @MainActor in
                try await Task.sleep(for: .milliseconds(150))
                await self.savePopupSizes()
            }
        }
        if let pending = pendingPopupSizes[name], pending.url == configUrl, pending.after == previous {
            pendingPopupSizes[name]?.after = resized
        } else {
            pendingPopupSizes[name] = (configUrl, previous, resized)
        }
    }

    /// Preserve newer edits, including a pop-up reassigned or resized since the hide.
    func savePopupSizes() async {
        let sizes = pendingPopupSizes.filter { name, change in
            configUrl == change.url && config.scratchpads[name] == change.after
        }
        pendingPopupSizes.removeAll()
        guard !sizes.isEmpty, isFileWrittenBySettings() else { return }
        var updated = doc
        for (name, pad) in doc.scratchpads {
            if let change = sizes[name], change.before == pad { updated.setScratchpad(name, change.after) }
        }
        guard updated != doc else { return }
        doc = updated
        guard saveState == .pending else { return }
        saveJob?.cancel()
        await save(alreadyApplied: true)
    }

    /// Changes the config from outside the Settings window, e.g. from the window panel
    func edit(_ change: (inout ConfigDocument) -> Void) {
        reloadIfFileChanged()
        change(&doc)
    }

    private func docDidChange(from oldValue: ConfigDocument) {
        if isReplacingDoc { return }
        recordHistory(oldValue)
        validate()
        scheduleSave()
    }

    private func validate() {
        let result = parseConfig(doc.toml)
        errors = result.errors.map { $0.description(.error) } + blankCommandPaths(doc.root).map { "[ERROR] \($0): Empty command" }
        warnings = result.warnings.map { $0.description(.warning) }
        if loadProblem == nil && errors.isEmpty { applyPreview(result.config) }
    }

    // MARK: - Undo

    /// Changes made in quick succession, like dragging a slider or typing, are undone together
    private func recordHistory(_ oldValue: ConfigDocument) {
        let now = Date()
        if undoStack.isEmpty || now.timeIntervalSince(lastEditTime) > 0.8 {
            undoStack.append(oldValue)
            if undoStack.count > 200 { undoStack.removeFirst() }
        }
        lastEditTime = now
        redoStack = []
        updateHistoryState()
    }

    func undo() {
        flushRawEdit()
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(doc)
        restore(previous)
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(doc)
        restore(next)
    }

    private func restore(_ state: ConfigDocument) {
        isReplacingDoc = true
        doc = state
        isReplacingDoc = false
        lastEditTime = .distantPast
        updateHistoryState()
        validate()
        resetRawText()
        scheduleSave()
    }

    private func updateHistoryState() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    // MARK: - Live preview of border and gaps

    /// Called after the config is loaded, by Settings or by anything else
    func onConfigReloaded() {
        if isUnitTest { return }
        captureCommittedAppearance()
        if doc != savedDoc && errors.isEmpty && loadProblem == nil {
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

    private func scheduleSave() {
        saveJob?.cancel()
        if doc == savedDoc {
            saveState = .saved
            return
        }
        if loadProblem != nil || !errors.isEmpty {
            saveState = .invalid
            restoreCommittedAppearance()
            return
        }
        saveState = .pending
        if isUnitTest { return }
        saveJob = Task.startUnstructured { @MainActor in
            try await Task.sleep(for: .milliseconds(500))
            // Its own task: cancelling the wait mustn't cancel a save that has started
            Task.startUnstructured { await self.save() }
        }
    }

    /// Saves right away, e.g. when the window closes
    func saveNow() {
        flushRawEdit()
        if saveState == .pending && !isSaving {
            saveJob?.cancel()
            Task.startUnstructured { await self.save() }
        }
    }

    private func save(alreadyApplied: Bool = false) async {
        guard !isSaving else { return scheduleSave() }
        guard doc != savedDoc, errors.isEmpty, loadProblem == nil else { return }
        isSaving = true
        defer { isSaving = false }
        let snapshot = doc
        let text = snapshot.toml
        do {
            let target = fileUrl.resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let previous = try? String(contentsOf: target, encoding: .utf8), previous != text {
                // Also when the file was changed elsewhere since it was loaded, so that those changes can be restored
                if !isBackedUp || previous != diskText { try backUp(previous) }
                isBackedUp = true
            }
            try text.write(to: target, atomically: true, encoding: .utf8)
        } catch {
            saveState = .failed(error.localizedDescription)
            return
        }
        diskText = text
        savedDoc = snapshot
        if alreadyApplied {
            // The atomic write replaced the watched file. No need to re-register hotkeys or rerun layout.
            syncConfigFileWatcher()
            saveState = .saved
            return
        }
        let result: ReloadConfigResult? = if let token: RunSessionGuard = .isServerEnabled {
            try? await runLightSession(.menuBarButton, token) { await reloadConfig_nonCancellable() }
        } else {
            await reloadConfig_nonCancellable()
        }
        if doc != snapshot {
            scheduleSave() // Changed while saving
        } else {
            saveState = switch result?.isOk {
                case true?: .saved
                case false?: .failed("Aeroman reported problems with the config")
                case nil: .failed("Saved, but Aeroman didn't reload it. Use Reload Config in the menu bar")
            }
        }
    }

    // MARK: - Backups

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

    /// Goes back to a backup. It can be undone
    func restoreBackup(_ url: URL) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        var parseErrors: [ConfigParseDiagnostic] = []
        let root = parseToml(text, &parseErrors)
        if parseErrors.isEmpty {
            cancelRawEdit()
            if loadProblem != nil { loadProblem = nil }
            doc = ConfigDocument(root: root)
            resetRawText()
        }
    }

    func revealConfigFile() {
        NSWorkspace.shared.activateFileViewerSelecting([fileUrl])
    }

    // MARK: - Config editor

    func editRawToml(_ text: String) {
        if text == rawText { return }
        rawText = text
        rawEditIsPending = true
        rawEditJob?.cancel()
        rawEditJob = Task.startUnstructured { @MainActor in
            try await Task.sleep(for: .milliseconds(600))
            self.flushRawEdit()
        }
    }

    /// Applies a pending edit of the config text right away, e.g. before closing the window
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

    /// Shows the config in the editor, unless the text there has unapplied edits
    func showDocInConfigEditor() {
        if !rawEditIsPending && rawErrors.isEmpty { resetRawText() }
    }

    func discardRawEdit() {
        cancelRawEdit()
        resetRawText()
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
        // Opening Settings or the window panel shouldn't stop the window manager while LaunchServices
        // reads every installed bundle. Running apps are available immediately, including the panel's app.
        if installedApps == nil, appScan == nil {
            appScan = Task.startUnstructured { @MainActor in
                self.installedApps = await Self.discoverInstalledApps()
                self.appScan = nil
                self.refreshEnvironment()
            }
        }
        desks = rememberedDesks().sorted { ($0.isCurrent ? 0 : 1, $0.monitorNames.joined()) < ($1.isCurrent ? 0 : 1, $1.monitorNames.joined()) }
        let sortedMonitors = globalSortedMonitorInfos
        displays = sortedMonitors.map { monitor in
            DisplayInfo(
                id: monitor.displayId,
                name: monitor.name,
                frame: CGRect(x: monitor.rect.topLeftX, y: monitor.rect.topLeftY, width: monitor.rect.width, height: monitor.rect.height),
                isMain: monitor.isMain,
            )
        }
        let focusedWorkspace = globalFocus.workspace.name
        workspaces = Workspace.all.map { workspace in
            var appIds: [String] = []
            for window in workspace.windowsForUser {
                if let appId = window.app.rawAppBundleId, !appIds.contains(appId) { appIds.append(appId) }
            }
            return WorkspaceInfo(
                name: workspace.name,
                displayId: workspace.nodeMonitorInfo?.displayId,
                isVisible: workspace.isVisible,
                isFocused: workspace.name == focusedWorkspace,
                appIds: appIds,
            )
        }
        var counts: [String: Int] = [:]
        for window in MacWindow.allWindows where window.lifeStatus == .alive {
            if let appId = window.app.rawAppBundleId { counts[appId, default: 0] += 1 }
        }
        windowCounts = counts
        let running = NSWorkspace.shared.runningApplications.filter { $0.processIdentifier != myPid && $0.activationPolicy == .regular }
        runningAppIds = Set(running.compactMap(\.bundleIdentifier))
        var apps = installedApps ?? []
        for app in running {
            if let appId = app.bundleIdentifier, !apps.contains(where: { $0.appId == appId }) {
                apps.append(AppIdentity(appId: appId, name: app.localizedName ?? appId))
            }
        }
        knownApps = apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// An app-name rule can also match an app that isn't running. Wait for the complete list before changing one.
    func waitForAppDiscovery() async {
        await appScan?.value
    }

    @concurrent private static func discoverInstalledApps() async -> [AppIdentity] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let dirs = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities", "\(home)/Applications"]
        var result: [AppIdentity] = []
        for dir in dirs {
            for file in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where file.hasSuffix(".app") {
                let url = URL(filePath: dir).appending(path: file)
                guard let appId = Bundle(url: url)?.bundleIdentifier, appId != aeroSpaceAppId,
                      !result.contains(where: { $0.appId == appId }) else { continue }
                let name = FileManager.default.displayName(atPath: url.path)
                result.append(AppIdentity(appId: appId, name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name))
            }
        }
        return result
    }

    func app(_ appId: String) -> AppIdentity {
        knownApps.first { $0.appId == appId } ?? AppIdentity(appId: appId, name: appId)
    }

    /// Drops cached icons and transient Settings UI state once the window closes, while keeping unsaved edits and
    /// undo history intact
    func releaseViewCaches() {
        iconCache.removeAll()
        highlightedAppId = nil
        isShowingConfigEditor = false
    }

    func icon(_ appId: String) -> NSImage {
        if let icon = iconCache[appId] { return icon }
        let icon = NSWorkspace.shared.urlForApplication(withBundleIdentifier: appId).map { NSWorkspace.shared.icon(forFile: $0.path) }
            ?? NSWorkspace.shared.icon(for: .application)
        iconCache[appId] = icon
        return icon
    }

    func forget(desk: RememberedDesk) {
        forgetDesk(desk.key)
        desks = rememberedDesks()
    }

    /// Runs an AeroSpace command. Returns an error message
    @discardableResult
    func run(_ command: String, windowId: OpaqueWindowId? = nil) async -> String? {
        guard let token: RunSessionGuard = .isServerEnabled else { return "Aeroman is disabled" }
        guard let shell = parseCommand(command, allowExecAndForget: true, allowEval: false).cmdOrNil else {
            return "Can't parse '\(command)'"
        }
        let result = try? await runLightSession(.menuBarButton, token) {
            var env = CmdEnv.defaultEnv
            if let windowId { env = env.withWindowId(windowId) }
            return await shell.run(env, .emptyStdin)
        }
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

    /// Safety net when the Settings window tears down so hotkeys cannot stay suspended if a recorder didn't stop first
    func endAllKeyRecordings() {
        guard hotkeySuspensions > 0 || isRecordingKey else { return }
        hotkeySuspensions = 0
        isRecordingKey = false
        Task.startUnstructured { await activateMode_nonCancellable(activeMode) }
    }
}

extension ConfigDocument {
    /// Use the draft keyboard layout for both recording and finding assignments.
    var keyNotations: [String: Key] {
        guard let mapping = get(["key-mapping"]) else { return KeyMapping().resolve() }
        let version = int("config-version").flatMap(ConfigVersion.init(rawValue:)) ?? .min
        var context = ConfigParserContext(configVersion: version, errors: [], warnings: [])
        return parseKeyMapping(mapping, .rootKey("key-mapping"), &context).resolve()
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
    for event in AutomationEvent.allCases {
        result += blankRows(root[event.rawValue], event.rawValue, singleMustBeFilled: false)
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
