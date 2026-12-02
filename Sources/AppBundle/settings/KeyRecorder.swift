import AppKit
import Common
import HotKey
import SwiftUI

/// Click, then press a shortcut. AeroSpace's own hotkeys are paused meanwhile, so that they can be recorded too
struct KeyRecorder: View {
    @ObservedObject var model: SettingsModel
    let notation: String
    var startRecording = false
    var placeholder = "Record Shortcut"
    let onRecord: (String) -> Void
    @State private var isRecording = false
    @State private var monitor: Any? = nil
    @State private var problem: String? = nil

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Button {
                isRecording ? stop() : start()
            } label: {
                Group {
                    if isRecording {
                        Text("Type shortcut…").foregroundStyle(Color.accentColor)
                    } else if notation.isEmpty {
                        Text(placeholder).foregroundStyle(.secondary)
                    } else {
                        Keycaps(notation: notation)
                    }
                }
                .font(.callout)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .frame(minHeight: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(isRecording ? Color.accentColor : .clear, lineWidth: 1.5)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(isRecording ? Color.accentColor.opacity(0.08) : .clear)),
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help(isRecording ? "Press the new shortcut. AeroSpace shortcuts are paused meanwhile. Esc cancels" : "Click to change")
            if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
        }
        .animation(.easeOut(duration: 0.15), value: isRecording)
        .onAppear { if startRecording { start() } }
        .onDisappear { stop() }
    }

    private func start() {
        if isRecording { return }
        problem = nil
        isRecording = true
        model.beginRecordingKey()
        let mapping = model.keyNotations
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let modifiers = event.modifierFlags.intersection([.option, .control, .command, .shift])
            let keyCode = event.keyCode
            MainActor.assumeIsolated {
                if keyCode == 53 && modifiers.isEmpty { // Esc
                    stop()
                } else if let notation = keyNotation(keyCode: keyCode, modifiers: modifiers, mapping) {
                    onRecord(notation)
                    stop()
                } else {
                    problem = "AeroSpace can't bind this key"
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
            .font(.system(size: 12, weight: .medium, design: .rounded))
            .foregroundStyle(.primary)
            .frame(minWidth: 14)
            .padding(.horizontal, 5)
            .padding(.vertical, 2.5)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .shadow(color: .black.opacity(0.18), radius: 0, y: 1),
            )
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
    }
}

/// `alt-shift-h` as keycaps
struct Keycaps: View {
    let notation: String

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(keycapLabels(notation).enumerated()), id: \.offset) { _, label in Keycap(label: label) }
        }
    }
}
