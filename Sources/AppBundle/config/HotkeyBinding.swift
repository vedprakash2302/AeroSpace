import AppKit
import Common
import Foundation
import HotKey

@MainActor private var hotkeys: [String: HotKey] = [:]
@MainActor private var nextBindingId: UInt64 = 0

/// A direct app switch can be superseded while the session asks macOS which window is focused.
/// Relative navigation and repeated commands such as resize must still run once per press.
@MainActor final class AppSwitchShortcut {
    private static var latest: AppSwitchShortcut?
    private static var sequence: UInt64 = 0

    enum Stage: String {
        case dispatch, focusQuery, focusCache, modelRefresh, command, layout
        case appLookup, unhide, popupPlacement
    }

    enum Action: String {
        case show, dismiss, keptOpen, focusInPlace, launch, reopen, focus, unminimize
    }

    enum Outcome: String {
        case completed, failed, superseded, cancelled, disabled, bindingRemoved
    }

    // Numbers are local to this process. Never keep the binding, app name, arguments, or command output.
    private let id: UInt64
    private let received = ContinuousClock.now
    private let log: @MainActor (String) -> Void
    private var replacedBy: CmdKind?
    private var activationPid: pid_t?
    private var finished = false
    private var stage = Stage.dispatch
    var action: Action?

    private init(_ kind: CmdKind, bindingId: UInt64, log: @escaping @MainActor (String) -> Void) {
        Self.sequence &+= 1
        id = Self.sequence
        self.log = log
        log("App switch #\(id): received \(kind.rawValue) (binding \(bindingId))")
    }

    static func register(
        _ commands: Shell<any Command>?, bindingId: UInt64 = 0,
        log: @escaping @MainActor (String) -> Void = { eventLog($0) },
    ) -> AppSwitchShortcut? {
        guard case .cmd(let command) = commands else { return nil }
        let press: AppSwitchShortcut?
        switch command {
            case let focus as FocusAppCommand where focus.args.cycle:
                press = nil
            case is ScratchpadCommand, is FocusAppCommand:
                press = AppSwitchShortcut(command.info.kind, bindingId: bindingId, log: log)
            case is WorkspaceCommand, is WorkspaceBackAndForthCommand, is FocusCommand, is FocusMonitorCommand, is FocusBackAndForthCommand:
                press = nil
            default: return nil
        }
        latest?.replacedBy = command.info.kind
        latest = press
        return press
    }

    func checkCurrent(at stage: Stage = .dispatch) throws {
        self.stage = stage
        if self !== Self.latest {
            finish(.superseded)
            throw CancellationError()
        }
    }

    func runCommand(_ commands: Shell<any Command>?) async {
        guard let commands else { return finish(.bindingRemoved) }
        stage = .command
        log("App switch #\(id): command started (+\(elapsedMs) ms)")
        let result = await commands.run(CmdEnv(appSwitch: self), .emptyStdin)
        if result.exitCode.rawValue != EXIT_CODE_ZERO { finish(.failed) }
        stage = .layout
    }

    func expectActivation(_ pid: pid_t, action: Action) {
        self.action = action
        activationPid = pid
    }

    /// A command can finish before macOS activates the app. Log at most one matching notification
    /// for the latest request. This records timing, not proof that the shortcut caused the activation.
    static func observedActivation(_ pid: pid_t, now: ContinuousClock.Instant = .now) {
        guard let press = latest, press.activationPid == pid else { return }
        press.activationPid = nil
        let elapsed = now - press.received
        guard elapsed >= .zero, elapsed < .seconds(1) else { return }
        press.log("App switch #\(press.id): target activation observed (+\(Int(elapsed / .milliseconds(1))) ms)")
    }

    /// Some commands return success to the shell when a newer request takes over. Record that
    /// decision at the guard, and don't overwrite it when the session subsequently returns.
    func finish(_ outcome: Outcome, at checkpoint: Stage? = nil) {
        guard !finished else { return }
        finished = true
        if outcome != .completed { activationPid = nil }
        let by = outcome == .superseded ? replacedBy.map { " by \($0.rawValue)" } ?? "" : ""
        let detail = action.map { ", action: \($0.rawValue)" } ?? ""
        log("App switch #\(id): \(outcome.rawValue)\(by) (stage: \((checkpoint ?? stage).rawValue)\(detail), +\(elapsedMs) ms)")
    }

    private var elapsedMs: Int { Int((ContinuousClock.now - received) / .milliseconds(1)) }
}

@MainActor func resetHotKeys() {
    // Explicitly unregister all hotkeys. We cannot always rely on destruction of the HotKey object to trigger
    // unregistration because we might be running inside a hotkey handler that is keeping its HotKey object alive.
    if !hotkeys.isEmpty { eventLog("Shortcut bindings reset (suspended for Settings: \(hotkeySuspensions > 0))") }
    for (_, key) in hotkeys {
        key.isEnabled = false
    }
    hotkeys = [:]
}

extension HotKey {
    var isEnabled: Bool {
        get { !isPaused }
        set {
            if isEnabled != newValue {
                isPaused = !newValue
            }
        }
    }
}

@MainActor var activeMode: String? = mainModeId
/// While the Settings window records a shortcut, hotkeys stay off, even if the config is reloaded meanwhile
@MainActor var hotkeySuspensions = 0
@MainActor func activateMode_nonCancellable(_ targetMode: String?) async {
    let targetBindings = hotkeySuspensions > 0 ? [:] : targetMode.flatMap { config.modes[$0] }?.bindings ?? [:]
    for binding in targetBindings.values where !hotkeys.keys.contains(binding.descriptionWithKeyCode) {
        nextBindingId &+= 1
        let bindingId = nextBindingId
        hotkeys[binding.descriptionWithKeyCode] = HotKey(key: binding.keyCode, modifiers: binding.modifiers, keyDownHandler: {
            guard let activeMode else { return eventLog("Shortcut ignored: no active mode (binding \(bindingId))") }
            let commands = config.modes[activeMode]?.bindings[binding.descriptionWithKeyCode]?.commands
            if commands == nil { eventLog("Shortcut received without a current binding (binding \(bindingId))") }
            // Synchronous: even a shortcut superseded before the task starts must leave a receipt.
            let press = AppSwitchShortcut.register(commands, bindingId: bindingId)
            let kind: CmdKind? = if case .cmd(let command) = commands { command.info.kind } else { nil }
            Task.startUnstructured {
                guard let token = RunSessionGuard.isServerEnabled else {
                    press?.finish(.disabled)
                    return
                }
                broadcastEvent(.bindingTriggered(
                    mode: activeMode,
                    binding: binding.descriptionWithKeyNotation,
                ))
                do {
                    try await runLightSession(.hotkeyBinding, token, appSwitch: press, shortcutKind: kind) {
                        let current = config.modes[activeMode]?.bindings[binding.descriptionWithKeyCode]?.commands
                        if let press {
                            await press.runCommand(current)
                        } else {
                            _ = await current?.run(.defaultEnv, .emptyStdin)
                        }
                    }
                    press?.finish(.completed)
                } catch {
                    press?.finish(error is CancellationError ? .cancelled : .failed)
                    throw error
                }
            }
        })
    }
    for (binding, key) in hotkeys {
        key.isEnabled = targetBindings.keys.contains(binding)
    }
    let oldMode = activeMode
    activeMode = targetMode
    eventLog("Shortcut bindings updated (main: \(targetMode == mainModeId), configured: \(targetBindings.count), suspended for Settings: \(hotkeySuspensions > 0))")
    if oldMode != targetMode {
        broadcastEvent(.modeChanged(mode: targetMode))
        _ = await config.onModeChanged.run(.defaultEnv, .emptyStdin)
    }
}

struct HotkeyBinding: Equatable, Sendable {
    let modifiers: NSEvent.ModifierFlags
    let keyCode: Key
    let commands: Shell<any Command>
    let descriptionWithKeyCode: String
    let descriptionWithKeyNotation: String

    init(_ modifiers: NSEvent.ModifierFlags, _ keyCode: Key, _ commands: Shell<any Command>, descriptionWithKeyNotation: String) {
        self.modifiers = modifiers
        self.keyCode = keyCode
        self.commands = commands
        self.descriptionWithKeyCode = modifiers.isEmpty
            ? keyCode.toString()
            : modifiers.toString() + "-" + keyCode.toString()
        self.descriptionWithKeyNotation = descriptionWithKeyNotation
    }

    static func == (lhs: HotkeyBinding, rhs: HotkeyBinding) -> Bool {
        lhs.modifiers == rhs.modifiers &&
            lhs.keyCode == rhs.keyCode &&
            lhs.descriptionWithKeyCode == rhs.descriptionWithKeyCode &&
            lhs.commands.strictEquals(rhs.commands)
    }
}

func parseBindings(_ raw: OrderedJson, _ backtrace: ConfigBacktrace, _ c: inout ConfigParserContext, _ mapping: [String: Key]) -> [String: HotkeyBinding] {
    guard let rawTable = raw.asDictOrNil else {
        c.errors += [expectedActualTypeDiagnostic(expected: .table, actual: raw.tomlType, backtrace)]
        return [:]
    }
    var result: [String: HotkeyBinding] = [:]
    for (binding, rawCommand): (String, OrderedJson) in rawTable {
        let backtrace = backtrace + .key(binding)
        let binding = parseBinding(binding, backtrace, mapping)
            .map { modifiers, key -> HotkeyBinding in
                let commands = parseShellOfCommandsForConfig(rawCommand, backtrace, &c)
                return HotkeyBinding(modifiers, key, commands, descriptionWithKeyNotation: binding)
            }
            .getOrNil(appendErrorTo: &c.errors)
        if let binding {
            if result.keys.contains(binding.descriptionWithKeyCode) {
                c.errors.append(.init(backtrace, "'\(binding.descriptionWithKeyCode)' Binding redeclaration"))
            }
            result[binding.descriptionWithKeyCode] = binding
        }
    }
    return result
}

func parseBinding(_ raw: String, _ backtrace: ConfigBacktrace, _ mapping: [String: Key]) -> ResOrConfigParseDiagnostic<(NSEvent.ModifierFlags, Key)> {
    let rawKeys = raw.split(separator: "-")
    let modifiers: ResOrConfigParseDiagnostic<NSEvent.ModifierFlags> = rawKeys.dropLast()
        .mapAllOrFailure {
            modifiersMap[String($0)].toResult(.init(backtrace, "Can't parse modifiers in '\(raw)' binding"))
        }
        .map { NSEvent.ModifierFlags($0) }
    let key: ResOrConfigParseDiagnostic<Key> = rawKeys.last.flatMap { mapping[String($0)] }
        .toResult(.init(backtrace, "Can't parse the key in '\(raw)' binding"))
    return modifiers.flatMap { modifiers -> ResOrConfigParseDiagnostic<(NSEvent.ModifierFlags, Key)> in
        key.flatMap { key -> ResOrConfigParseDiagnostic<(NSEvent.ModifierFlags, Key)> in
            .success((modifiers, key))
        }
    }
}
