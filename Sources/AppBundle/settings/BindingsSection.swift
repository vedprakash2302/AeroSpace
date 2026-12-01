import AppKit
import Common
import HotKey
import SwiftUI

struct BindingsSection: View {
    @ObservedObject var model: SettingsModel
    @State private var mode = mainModeId
    @State private var selectedKey: String? = nil
    @State private var search = ""
    @State private var showNewBinding = false
    @State private var showNewMode = false
    @State private var newModeName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Key Bindings").font(.title2).bold()
                Text("Shortcuts for each binding mode. 'main' is the normal mode. Other modes are entered with the 'mode' command.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding([.horizontal, .top], 20)
            HStack {
                Picker("Mode", selection: $mode) {
                    ForEach(model.doc.modeNames, id: \.self) { Text($0).tag($0) }
                }
                .fixedSize()
                Button("New Mode…") { showNewMode = true }
                Button("Delete Mode") {
                    model.doc.removeMode(mode)
                    mode = mainModeId
                }
                .disabled(mode == mainModeId)
                Spacer()
                TextField("Search", text: $search).textFieldStyle(.roundedBorder).frame(width: 200)
                Button {
                    showNewBinding = true
                } label: {
                    Label("Add Binding", systemImage: "plus")
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            HSplitView {
                List(selection: $selectedKey) {
                    ForEach(filteredBindings, id: \.key) { binding in
                        HStack {
                            Text(prettyKey(binding.key))
                                .font(.system(.body, design: .rounded).weight(.medium))
                                .frame(width: 90, alignment: .leading)
                            Text(binding.commands.joined(separator: ", "))
                                .font(.system(.callout, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .tag(binding.key)
                        .help(binding.key)
                    }
                }
                .frame(minWidth: 320, idealWidth: 420)
                Group {
                    if let key = selectedKey, model.doc.bindings(mode: mode).contains(where: { $0.key == key }) {
                        BindingEditor(model: model, mode: mode, key: key) { selectedKey = $0 }
                    } else {
                        Text("Select a binding to edit it").foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChangeCompat(of: mode) { _ in selectedKey = nil }
        .sheet(isPresented: $showNewBinding) {
            NewBindingSheet(model: model, mode: mode) { selectedKey = $0 }
        }
        .alert("New binding mode", isPresented: $showNewMode) {
            TextField("Name, e.g. resize", text: $newModeName)
            Button("Create") {
                let name = newModeName.trimmingCharacters(in: .whitespaces)
                if !name.isEmpty {
                    model.doc.addMode(name)
                    mode = name
                }
                newModeName = ""
            }
            Button("Cancel", role: .cancel) { newModeName = "" }
        } message: {
            Text("Add a binding in another mode that runs 'mode <name>' to enter it.")
        }
    }

    private var filteredBindings: [KeyBindingDraft] {
        let all = model.doc.bindings(mode: mode)
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        if query.isEmpty { return all }
        return all.filter { $0.key.lowercased().contains(query) || $0.commands.joined(separator: " ").lowercased().contains(query) }
    }
}

private struct BindingEditor: View {
    @ObservedObject var model: SettingsModel
    let mode: String
    let key: String
    let onRename: (String) -> Void
    @State private var renameProblem: String? = nil

    var body: some View {
        Form {
            Section("Shortcut") {
                KeyRecorder(model: model, notation: key) { newKey in
                    if newKey == key { return }
                    if let existing = model.doc.bindings(mode: mode).first(where: { $0.key == newKey }) {
                        renameProblem = "\(prettyKey(newKey)) is already used for: \(existing.commands.joined(separator: ", "))"
                        return
                    }
                    renameProblem = nil
                    model.doc.renameBinding(mode: mode, from: key, to: newKey)
                    onRename(newKey)
                }
                if let renameProblem { Text(renameProblem).foregroundStyle(.red).font(.callout) }
                Text("Config notation: \(key)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Section("Commands, run in order") {
                CommandListEditor(commands: model.binding(
                    { $0.bindings(mode: mode).first { $0.key == key }?.commands ?? [] },
                    { $0.setBinding(mode: mode, key: key, commands: $1) },
                ))
            }
            Section {
                Button("Delete Binding", role: .destructive) {
                    model.doc.removeBinding(mode: mode, key: key)
                    onRename("")
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct NewBindingSheet: View {
    @ObservedObject var model: SettingsModel
    let mode: String
    let onAdd: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var commands: [String] = [""]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section("Shortcut") {
                    KeyRecorder(model: model, notation: key, startRecording: true) { key = $0 }
                    if let existing = model.doc.bindings(mode: mode).first(where: { $0.key == key }) {
                        Text("Already used for: \(existing.commands.joined(separator: ", "))").foregroundStyle(.red).font(.callout)
                    }
                }
                Section("Commands, run in order") {
                    CommandListEditor(commands: $commands)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    model.doc.setBinding(mode: mode, key: key, commands: commands)
                    onAdd(key)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(key.isEmpty || commands.allSatisfy(\.isEmpty) || model.doc.bindings(mode: mode).contains { $0.key == key })
            }
            .padding()
        }
        .frame(width: 520, height: 440)
    }
}

/// Click, then press a shortcut. AeroSpace's own hotkeys are paused meanwhile, so that they can be recorded too
struct KeyRecorder: View {
    @ObservedObject var model: SettingsModel
    let notation: String
    var startRecording = false
    let onRecord: (String) -> Void
    @State private var isRecording = false
    @State private var monitor: Any? = nil
    @State private var problem: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(isRecording ? "Press a shortcut…" : (notation.isEmpty ? "Not set" : prettyKey(notation)))
                    .font(.system(.title3, design: .rounded).weight(.medium))
                    .foregroundStyle(isRecording ? Color.accentColor : .primary)
                    .frame(minWidth: 160, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).strokeBorder(isRecording ? Color.accentColor : .secondary.opacity(0.4)))
                Button(isRecording ? "Cancel" : "Record") { isRecording ? stop() : start() }
            }
            if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
            if isRecording {
                Text("AeroSpace shortcuts are paused while recording. Esc cancels.").font(.caption).foregroundStyle(.secondary)
            }
        }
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
func prettyKey(_ notation: String) -> String {
    let parts = notation.split(separator: "-").map(String.init)
    guard let key = parts.last else { return notation }
    let order = ["ctrl", "alt", "shift", "cmd"]
    let modifiers = parts.dropLast().sorted { (order.firstIndex(of: $0) ?? 9) < (order.firstIndex(of: $1) ?? 9) }
    let keyText = keySymbols[key] ?? (key.count == 1 ? key.uppercased() : key.prefix(1).uppercased() + key.dropFirst())
    return modifiers.map { modifierSymbols[$0] ?? $0 }.joined() + keyText
}
