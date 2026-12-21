import AppKit
import Common
import HotKey
import SwiftUI

/// Click, then press a shortcut — or open the inline modifier builder (e.g. Hyper ⌃⌥⌘ + letter) when another launcher
/// currently captures that chord. AeroSpace's own hotkeys are paused while recording.
struct KeyRecorder: View {
    @ObservedObject var model: SettingsModel
    let notation: String
    var startRecording = false
    var placeholder = "+ Shortcut"
    var onClear: (() -> Void)? = nil
    var mode: String = mainModeId
    var conflictDescription: ((String) -> String?)? = nil
    let onRecord: (String) -> Void

    @State private var isRecording = false
    @State private var isHovered = false
    @State private var showBuilder = false
    @State private var pendingConflict: (key: String, owner: String)? = nil
    @State private var showingAssignment = false
    @State private var monitor: Any? = nil
    @State private var problem: String? = nil

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            HStack(spacing: 4) {
                Button {
                    isRecording ? stop() : start()
                } label: {
                    HStack(spacing: 4) {
                        if isRecording {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 6, height: 6)
                            Text("Press key…")
                                .foregroundStyle(Color.accentColor)
                                .fontWeight(.medium)
                            Text("⎋")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else if notation.isEmpty {
                            Text(placeholder)
                                .foregroundStyle(isHovered ? .primary : .secondary)
                        } else {
                            Keycaps(notation: notation)
                        }
                    }
                    .font(.callout)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .frame(minHeight: 26)
                    .background(pillBackground)
                    .overlay(pillBorder)
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help(recordingHelp)

                if isRecording {
                    Button {
                        stop()
                        showBuilder = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.06)))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help("Build shortcut manually (useful if another app currently grabs this chord)")
                } else if !notation.isEmpty, let onClear, isHovered {
                    Button(action: onClear) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help("Remove shortcut")
                }
            }
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.12)) { isHovered = hovering }
            }
            .popover(isPresented: $showBuilder, arrowEdge: .bottom) {
                ShortcutBuilderPopover(model: model, initialNotation: notation) { built in
                    showBuilder = false
                    Task.startUnstructured { @MainActor in
                        handleRecorded(built)
                    }
                }
            }
            .popover(isPresented: Binding(get: { pendingConflict != nil }, set: { if !$0 { pendingConflict = nil } }), arrowEdge: .bottom) {
                if let conflict = pendingConflict {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 6) {
                            Keycaps(notation: conflict.key)
                            Text("is already assigned").font(.headline)
                        }
                        Text("Currently used for: \(conflict.owner)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        DisclosureGroup("Show existing assignment", isExpanded: $showingAssignment) {
                            AssignmentDetails(model: model, key: conflict.key, mode: mode)
                        }
                        HStack {
                            Button("Cancel") { pendingConflict = nil }
                            Spacer()
                            Button("Choose another") { pendingConflict = nil; start() }
                            Button("Replace") {
                                let key = conflict.key
                                pendingConflict = nil
                                onRecord(key)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(14)
                    .frame(width: 365)
                }
            }

            if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
        }
        .animation(.easeOut(duration: 0.14), value: isRecording)
        .onAppear { if startRecording { start() } }
        .onDisappear { stop() }
    }

    @ViewBuilder private var pillBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        if isRecording {
            shape.fill(Color.accentColor.opacity(0.1))
        } else if notation.isEmpty {
            shape.fill(isHovered ? Color.primary.opacity(0.05) : .clear)
        } else {
            shape.fill(isHovered ? Color.primary.opacity(0.05) : Color.primary.opacity(0.02))
        }
    }

    @ViewBuilder private var pillBorder: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        if isRecording {
            shape.strokeBorder(Color.accentColor, lineWidth: 1.5)
        } else if notation.isEmpty {
            shape.strokeBorder(
                Color.primary.opacity(isHovered ? 0.3 : 0.16),
                style: StrokeStyle(lineWidth: 1, dash: [3.5, 2.5]),
            )
        } else {
            shape.strokeBorder(Color.primary.opacity(isHovered ? 0.22 : 0.1), lineWidth: 0.8)
        }
    }

    private var recordingHelp: String {
        isRecording
            ? "Press your shortcut now (Esc cancels), or click the builder icon if another app intercepts this chord"
            : (notation.isEmpty ? "Click to assign a shortcut" : "Click to change shortcut")
    }

    private func handleRecorded(_ recorded: String) {
        if recorded == notation { return }
        if let owner = conflictDescription?(recorded) {
            showingAssignment = false
            pendingConflict = (recorded, owner)
        } else {
            onRecord(recorded)
        }
    }

    private func start() {
        if isRecording { return }
        problem = nil
        pendingConflict = nil
        isRecording = true
        model.beginRecordingKey()
        let mapping = model.doc.keyNotations
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let modifiers = event.modifierFlags.intersection([.option, .control, .command, .shift])
            let keyCode = event.keyCode
            MainActor.assumeIsolated {
                if keyCode == 53 && modifiers.isEmpty { // Esc
                    stop()
                } else if let notation = keyNotation(keyCode: keyCode, modifiers: modifiers, mapping) {
                    stop()
                    handleRecorded(notation)
                } else {
                    problem = "Aeroman can't bind this key"
                }
            }
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if isRecording {
            isRecording = false
            model.endRecordingKey()
        }
    }
}

struct AssignmentDetails: View {
    @ObservedObject var model: SettingsModel
    let key: String
    let mode: String

    var body: some View {
        if let binding = model.doc.bindingConflict(for: key, mode: mode) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Shortcut set: \(mode == mainModeId ? "Normal" : mode.capitalized)").foregroundStyle(.secondary)
                ForEach(binding.commands.indices, id: \.self) { i in
                    Text(model.actionName(binding.commands[i])).textSelection(.enabled)
                }
            }.font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
        }
    }
}

/// Lets the user choose modifiers (including a 1-click Hyper ⌃⌥⌘ preset) and tap a single unmodified key.
/// Helpful when migrating hotkeys out of another launcher that still intercepts the full chord.
private struct ShortcutBuilderPopover: View {
    @ObservedObject var model: SettingsModel
    let initialNotation: String
    let onCommit: (String) -> Void

    @State private var useCtrl = true
    @State private var useAlt = true
    @State private var useShift = false
    @State private var useCmd = true
    @State private var keyName = ""
    @State private var keyMonitor: Any? = nil

    private var builtNotation: String? {
        guard !keyName.isEmpty else { return nil }
        var mods: [String] = []
        if useCtrl { mods.append("ctrl") }
        if useAlt { mods.append("alt") }
        if useShift { mods.append("shift") }
        if useCmd { mods.append("cmd") }
        return mods.isEmpty ? keyName : (mods + [keyName]).joined(separator: "-")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Build Shortcut").font(.headline)
            Text("Pick modifiers, then tap a letter or number. Works even while another launcher still owns the chord.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                ModChip(label: "⌃", isOn: $useCtrl)
                ModChip(label: "⌥", isOn: $useAlt)
                ModChip(label: "⇧", isOn: $useShift)
                ModChip(label: "⌘", isOn: $useCmd)
                Spacer(minLength: 4)
                Button("Hyper ⌃⌥⌘") {
                    useCtrl = true
                    useAlt = true
                    useShift = false
                    useCmd = true
                }
                .font(.caption.weight(.medium))
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            HStack {
                Text("Key").font(.callout).foregroundStyle(.secondary)
                Spacer()
                if let built = builtNotation {
                    Keycaps(notation: built)
                } else {
                    Text("Tap any key…")
                        .font(.callout)
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.accentColor.opacity(0.1)))
                }
            }
            .padding(.top, 2)

            HStack {
                Spacer()
                if let built = builtNotation {
                    Button("Assign") { onCommit(built) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
        }
        .padding(14)
        .frame(width: 280)
        .onAppear {
            seedFromInitial()
            installKeyCapture()
        }
        .onDisappear { removeKeyCapture() }
    }

    private func seedFromInitial() {
        guard !initialNotation.isEmpty else { return }
        let (mods, key) = splitNotation(initialNotation)
        let parts = Set(mods.split(separator: "-").map(String.init))
        if !parts.isEmpty {
            useCtrl = parts.contains("ctrl")
            useAlt = parts.contains("alt")
            useShift = parts.contains("shift")
            useCmd = parts.contains("cmd")
        }
        keyName = key
    }

    private func installKeyCapture() {
        model.beginRecordingKey()
        let mapping = model.doc.keyNotations
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let code = event.keyCode
            if code == 53 { return event } // Let Esc dismiss the popover
            MainActor.assumeIsolated {
                if let name = keyNotation(keyCode: code, modifiers: [], mapping) {
                    keyName = name
                    if let built = builtNotation { onCommit(built) }
                }
            }
            return nil
        }
    }

    private func removeKeyCapture() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            model.endRecordingKey()
        }
        keyMonitor = nil
    }
}

private struct ModChip: View {
    let label: String
    @Binding var isOn: Bool

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            Text(label)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .frame(width: 28, height: 26)
                .foregroundStyle(isOn ? Color.white : .primary)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isOn ? Color.accentColor : Color.primary.opacity(0.08)),
                )
        }
        .buttonStyle(.plain)
        .focusable(false)
    }
}

func keyNotation(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, _ mapping: [String: Key]) -> String? {
    guard let key = Key(carbonKeyCode: UInt32(keyCode)) else { return nil }
    let names = mapping.filter { $0.value == key }.map(\.key).sorted { ($0.count, $0) < ($1.count, $1) }
    guard let name = names.first else { return nil }
    return modifiers.isEmpty ? name : modifiers.toString() + "-" + name
}

private let modifierSymbols = ["ctrl": "⌃", "alt": "⌥", "shift": "⇧", "cmd": "⌘"]
private let keySymbols = [
    "minus": "-", "equal": "=", "comma": ",", "period": ".", "slash": "/", "semicolon": ";", "quote": "'",
    "leftSquareBracket": "[", "rightSquareBracket": "]", "backslash": "\\", "backtick": "`", "tab": "⇥", "enter": "↩",
    "esc": "⎋", "space": "Space", "backspace": "⌫", "left": "←", "right": "→", "up": "↑", "down": "↓",
]

/// `alt-shift-h` -> `⌥⇧H`
func prettyKey(_ notation: String) -> String { keycapLabels(notation).joined() }

/// `alt-shift-h` -> [`⌥`, `⇧`, `H`]. Modifiers come in the order macOS shows them
func keycapLabels(_ notation: String) -> [String] {
    let (modifiers, key) = splitNotation(notation)
    let order = ["ctrl", "alt", "shift", "cmd"]
    let sorted = modifiers.split(separator: "-").map(String.init)
        .sorted { (order.firstIndex(of: $0) ?? 9) < (order.firstIndex(of: $1) ?? 9) }
    return sorted.map { modifierSymbols[$0] ?? $0 } + [keyLabel(key)]
}

func keyLabel(_ key: String) -> String {
    keySymbols[key] ?? (key.count == 1 ? key.uppercased() : key.prefix(1).uppercased() + key.dropFirst())
}

/// A single key, drawn like a key on a keyboard
struct Keycap: View {
    let label: String

    var body: some View {
        Text(label)
            .font(.system(size: 11.5, weight: .medium, design: .rounded))
            .foregroundStyle(.primary)
            .frame(minWidth: 14)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .shadow(color: .black.opacity(0.14), radius: 0, y: 0.8),
            )
            .overlay(RoundedRectangle(cornerRadius: 4.5, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
    }
}

/// `alt-shift-h` as keycaps
struct Keycaps: View {
    let notation: String

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(Array(keycapLabels(notation).enumerated()), id: \.offset) { _, label in Keycap(label: label) }
        }
    }
}
