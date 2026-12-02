import AppKit
import Common
import SwiftUI

/// Every window rule in order, for full control. The Apps pane shows the same rules per app
struct AllRulesSheet: View {
    @ObservedObject var model: SettingsModel
    @State private var selectedRuleIndex: Int? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("All Rules").font(.title2).bold()
                Text("What happens when a new window appears. Rules are checked from top to bottom. " +
                    "The first rule that matches stops the checks, unless it's set to also run the rules below it.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 12)
            HSplitView {
                ruleList.frame(minWidth: 280, idealWidth: 330, maxWidth: 460)
                Group {
                    if let index = selectedRuleIndex, model.doc.rules.indices.contains(index) {
                        RuleEditor(model: model, index: index)
                    } else {
                        Text(model.doc.rules.isEmpty ? "No rules yet. Add one with +" : "Select a rule to edit it")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(minWidth: 860, idealWidth: 920, minHeight: 560, idealHeight: 620)
    }

    private var ruleList: some View {
        VStack(spacing: 0) {
            List(selection: $selectedRuleIndex) {
                ForEach(Array(model.doc.rules.enumerated()), id: \.offset) { index, rule in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text("\(index + 1).").foregroundStyle(.secondary).monospacedDigit()
                            Text(rule.conditionSummary).lineLimit(1)
                            if rule.checkFurtherCallbacks {
                                Image(systemName: "arrow.down.to.line").foregroundStyle(.secondary).help("Also runs the rules below it")
                            }
                        }
                        Text(rule.commands.isEmpty ? "No actions" : rule.commands.joined(separator: ", "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .tag(index)
                }
                .onMove { from, to in
                    var rules = model.doc.rules
                    rules.move(fromOffsets: from, toOffset: to)
                    model.doc.rules = rules
                    selectedRuleIndex = nil
                }
            }
            Divider()
            HStack(spacing: 2) {
                Button { addRule() } label: { Image(systemName: "plus") }.help("Add a rule")
                Button { removeRule() } label: { Image(systemName: "minus") }
                    .disabled(selectedRuleIndex == nil).help("Delete the selected rule")
                Button { duplicateRule() } label: { Image(systemName: "plus.square.on.square") }
                    .disabled(selectedRuleIndex == nil).help("Duplicate the selected rule")
                Divider().frame(height: 16)
                Button { moveRule(by: -1) } label: { Image(systemName: "arrow.up") }
                    .disabled((selectedRuleIndex ?? 0) == 0).help("Move up")
                Button { moveRule(by: 1) } label: { Image(systemName: "arrow.down") }
                    .disabled(selectedRuleIndex.map { $0 >= model.doc.rules.count - 1 } ?? true).help("Move down")
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(6)
        }
    }

    private func addRule() {
        var rule = WindowRuleDraft()
        rule.appId = model.knownApps.first { model.runningAppIds.contains($0.appId) }?.appId ?? ""
        rule.commands = ["layout floating"]
        var rules = model.doc.rules
        rules.insert(rule, at: 0)
        model.doc.rules = rules
        selectedRuleIndex = 0
    }

    private func removeRule() {
        var rules = model.doc.rules
        guard let index = selectedRuleIndex, rules.indices.contains(index) else { return }
        rules.remove(at: index)
        model.doc.rules = rules
        selectedRuleIndex = rules.isEmpty ? nil : min(index, rules.count - 1)
    }

    private func duplicateRule() {
        var rules = model.doc.rules
        guard let index = selectedRuleIndex, rules.indices.contains(index) else { return }
        rules.insert(rules[index], at: index + 1)
        model.doc.rules = rules
        selectedRuleIndex = index + 1
    }

    private func moveRule(by delta: Int) {
        var rules = model.doc.rules
        guard let index = selectedRuleIndex, rules.indices.contains(index) else { return }
        let target = index + delta
        guard rules.indices.contains(target) else { return }
        rules.swapAt(index, target)
        model.doc.rules = rules
        selectedRuleIndex = target
    }
}

private struct RuleEditor: View {
    @ObservedObject var model: SettingsModel
    let index: Int

    private var rule: Binding<WindowRuleDraft> {
        model.binding(
            { $0.rules.indices.contains(index) ? $0.rules[index] : WindowRuleDraft() },
            { doc, rule in
                var rules = doc.rules
                if rules.indices.contains(index) { rules[index] = rule }
                doc.rules = rules
            },
        )
    }

    var body: some View {
        Form {
            Section("Which windows") {
                Picker("Condition", selection: usesCommand) {
                    Text("Window properties").tag(false)
                    Text("A command succeeds").tag(true)
                }
                .pickerStyle(.segmented)
                if rule.wrappedValue.commandCondition != nil {
                    CommandField(command: Binding(
                        get: { rule.wrappedValue.commandCondition ?? "" },
                        set: { rule.wrappedValue.commandCondition = $0 },
                    ))
                    Text("For example 'test %{app-bundle-id} == com.apple.Safari'. The rule matches when the command exits with 0.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    HStack {
                        TextField("App ID", text: rule.appId, prompt: Text("Any app"))
                        Menu {
                            ForEach(model.knownApps.filter { model.runningAppIds.contains($0.appId) }) { app in
                                Button("\(app.name) — \(app.appId)") { rule.wrappedValue.appId = app.appId }
                            }
                        } label: {
                            Image(systemName: "app.badge")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("Pick a running app")
                    }
                    RegexField(title: "App name contains", text: rule.appNameRegexSubstring)
                    RegexField(title: "Window title contains", text: rule.windowTitleRegexSubstring)
                    TextField("On workspace", text: rule.workspace, prompt: Text("Any workspace"))
                    Picker("When", selection: rule.duringAeroSpaceStartup) {
                        Text("Always").tag(Bool?.none)
                        Text("Only when AeroSpace starts").tag(Bool?.some(true))
                        Text("Only after AeroSpace has started").tag(Bool?.some(false))
                    }
                    Text("App name and title are regular expressions, and case doesn't matter. Empty fields match anything.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("What to do") {
                Picker("Layout", selection: layoutChoice) {
                    Text("Don't change").tag("")
                    Text("Float").tag("layout floating")
                    Text("Tile").tag("layout tiling")
                }
                Toggle("Make sticky", isOn: stickyToggle)
                Picker("Move to workspace", selection: workspaceChoice) {
                    Text("Don't move").tag("")
                    ForEach(workspaceOptions, id: \.self) { Text($0).tag($0) }
                }
                Toggle("Also run the rules below it that match", isOn: rule.checkFurtherCallbacks)
                DisclosureGroup("All commands (\(rule.wrappedValue.commands.count))") {
                    CommandListEditor(commands: rule.commands, emptyText: "No commands. A rule needs at least one")
                }
            }
            Section("Running apps it matches") {
                let matching = model.knownApps.filter { app in
                    model.runningAppIds.contains(app.appId) &&
                        rule.wrappedValue.matches(WindowFacts(appId: app.appId, appName: app.name, title: "", workspace: "")) == true
                }
                if rule.wrappedValue.commandCondition != nil {
                    Text("Command conditions can't be checked here").foregroundStyle(.secondary)
                } else if !rule.wrappedValue.windowTitleRegexSubstring.isEmpty {
                    Text("Depends on the window title").foregroundStyle(.secondary)
                } else if matching.isEmpty {
                    Text("None").foregroundStyle(.secondary)
                } else {
                    Text(matching.map(\.name).joined(separator: ", "))
                }
            }
        }
        .formStyle(.grouped)
    }

    private var usesCommand: Binding<Bool> {
        Binding(
            get: { rule.wrappedValue.commandCondition != nil },
            set: { rule.wrappedValue.commandCondition = $0 ? "true" : nil },
        )
    }

    private var layoutChoice: Binding<String> {
        Binding(
            get: { rule.wrappedValue.commands.first { $0 == "layout floating" || $0 == "layout tiling" } ?? "" },
            set: { newValue in
                var commands = rule.wrappedValue.commands.filter { $0 != "layout floating" && $0 != "layout tiling" }
                if !newValue.isEmpty { commands.insert(newValue, at: 0) }
                rule.wrappedValue.commands = commands
            },
        )
    }

    private var stickyToggle: Binding<Bool> {
        Binding(
            get: { rule.wrappedValue.commands.contains("sticky on") },
            set: { isOn in
                var commands = rule.wrappedValue.commands.filter { $0 != "sticky on" }
                if isOn { commands.append("sticky on") }
                rule.wrappedValue.commands = commands
            },
        )
    }

    private static let movePrefix = "move-node-to-workspace "

    private var workspaceChoice: Binding<String> {
        Binding(
            get: {
                rule.wrappedValue.commands.first { $0.hasPrefix(Self.movePrefix) }.map { String($0.dropFirst(Self.movePrefix.count)) } ?? ""
            },
            set: { newValue in
                var commands = rule.wrappedValue.commands
                let existing = commands.firstIndex { $0.hasPrefix(Self.movePrefix) }
                switch (existing, newValue.isEmpty) {
                    case (let index?, true): commands.remove(at: index)
                    case (let index?, false): commands[index] = Self.movePrefix + newValue
                    case (nil, false): commands.append(Self.movePrefix + newValue)
                    case (nil, true): break
                }
                rule.wrappedValue.commands = commands
            },
        )
    }

    private var workspaceOptions: [String] {
        let current = workspaceChoice.wrappedValue
        let names = model.workspaceNames
        return current.isEmpty || names.contains(current) ? names : names + [current]
    }
}

struct RegexField: View {
    let title: String
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            TextField(title, text: $text, prompt: Text("Anything"))
            if !text.isEmpty, case .failure(let problem) = CaseInsensitiveRegex.new(text) {
                Text(problem).font(.caption).foregroundStyle(.red)
            }
        }
    }
}
