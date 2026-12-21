import AppKit
import Common
import SwiftUI

/// Every window rule in order, for full control. The Apps pane shows the same rules per app
struct WindowRulesView: View {
    @ObservedObject var model: SettingsModel
    @State private var selectedRuleIndex: Int? = nil
    private enum Editor: Identifiable, Hashable {
        case new, existing(Int)
        var id: Self { self }
    }

    @State private var editor: Editor?
    @State private var newRule = WindowRuleDraft()

    var body: some View {
        ruleList.sheet(item: $editor) { target in
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(target == .new ? "New window rule" : "Window rule").font(.title2.bold())
                    Spacer()
                    if target == .new {
                        Button("Cancel") { editor = nil }.keyboardShortcut(.cancelAction)
                        Button("Add rule") {
                            model.doc.rules.insert(newRule, at: 0)
                            selectedRuleIndex = 0
                            editor = nil
                        }.keyboardShortcut(.defaultAction)
                            .disabled(newRule.commands.isEmpty || (newRule.isEveryWindowRule && !newRule.checkFurtherCallbacks))
                            .help("Choose which windows to match. A rule for every window must also run the matching rules below it.")
                    } else {
                        Button("Done") { editor = nil }.keyboardShortcut(.defaultAction)
                    }
                }.padding(16)
                switch target {
                    case .new: RuleEditor(model: model, rule: $newRule)
                    case .existing(let index): RuleEditor(model: model, rule: rule(at: index))
                }
            }.frame(width: 530, height: 455)
        }
    }

    private var ruleList: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Applied in order when a window opens").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button {
                    newRule = WindowRuleDraft()
                    newRule.commands = ["layout floating"]
                    editor = .new
                } label: { Label("New rule", systemImage: "plus") }
            }.padding(.vertical, 12)
            List(selection: $selectedRuleIndex) {
                ForEach(Array(model.doc.rules.enumerated()), id: \.offset) { index, rule in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                Text("\(index + 1).").foregroundStyle(.secondary).monospacedDigit()
                                Text(rule.isAppWideRule && !rule.appId.isEmpty ? model.app(rule.appId).name : rule.conditionSummary).lineLimit(1)
                                if rule.checkFurtherCallbacks {
                                    Image(systemName: "arrow.down.to.line").foregroundStyle(.secondary).help("Also runs the rules below it")
                                }
                            }
                            Text(rule.commands.isEmpty ? "No actions" : rule.commands.map(model.actionName).joined(separator: " → "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button { selectedRuleIndex = index; editor = .existing(index) } label: { Image(systemName: "pencil") }
                            .buttonStyle(.borderless).help("Edit rule")
                    }.padding(.vertical, 4)
                    .tag(index)
                }
                .onMove { from, to in
                    var rules = model.doc.rules
                    rules.move(fromOffsets: from, toOffset: to)
                    model.doc.rules = rules
                    selectedRuleIndex = nil
                }
            }
            .listStyle(.plain).scrollContentBackground(.hidden)
            .overlay { if model.doc.rules.isEmpty { Text("No window rules yet").foregroundStyle(.secondary) } }
            Divider()
            HStack(spacing: 14) {
                Button { editor = selectedRuleIndex.map(Editor.existing) } label: { Image(systemName: "pencil") }
                    .disabled(selectedRuleIndex == nil).help("Edit selected rule")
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
            .padding(12)
        }
    }

    private func rule(at index: Int) -> Binding<WindowRuleDraft> {
        model.binding(
            { $0.rules.getOrNil(atIndex: index) ?? WindowRuleDraft() },
            { doc, rule in if doc.rules.indices.contains(index) { doc.rules[index] = rule } },
        )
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
    @Binding var rule: WindowRuleDraft
    @State private var choosingApp = false

    var body: some View {
        Form {
            Section("Which windows") {
                Picker("Condition", selection: usesCommand) {
                    Text("Window properties").tag(false)
                    Text("A command succeeds").tag(true)
                }
                .pickerStyle(.segmented)
                if rule.commandCondition != nil {
                    CommandField(command: Binding(
                        get: { rule.commandCondition ?? "" },
                        set: { rule.commandCondition = $0 },
                    ))
                    Text("For example 'test %{app-bundle-id} == com.apple.Safari'. The rule matches when the command exits with 0.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    HStack {
                        TextField("App ID", text: $rule.appId, prompt: Text("Any app"))
                        Button("Choose app…") { choosingApp = true }
                            .popover(isPresented: $choosingApp) {
                                AppPicker(model: model, excluded: []) { app in
                                    choosingApp = false
                                    rule.appId = app.appId
                                }
                            }
                    }
                    RegexField(title: "App name contains", text: $rule.appNameRegexSubstring)
                    RegexField(title: "Window title contains", text: $rule.windowTitleRegexSubstring)
                    TextField("On workspace", text: $rule.workspace, prompt: Text("Any workspace"))
                    Picker("When", selection: $rule.duringAeroSpaceStartup) {
                        Text("Always").tag(Bool?.none)
                        Text("Only when Aeroman starts").tag(Bool?.some(true))
                        Text("Only after Aeroman has started").tag(Bool?.some(false))
                    }
                    Text("App name and title are regular expressions, and case doesn't matter. Empty fields match anything.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("What to do") {
                Picker("Placement", selection: placementChoice) {
                    Text("Don't change").tag("")
                    Text("Tile").tag("layout tiling")
                    Text("Float").tag("layout floating")
                    Text("Pin").tag("sticky on")
                }
                .help("Pin: floats and stays visible on every workspace")
                Picker("Move to workspace", selection: workspaceChoice) {
                    Text("Don't move").tag("")
                    ForEach(workspaceOptions, id: \.self) { Text($0).tag($0) }
                }
                Toggle("Also run matching rules below this one", isOn: $rule.checkFurtherCallbacks)
                DisclosureGroup("All commands (\(rule.commands.count))") {
                    CommandListEditor(commands: $rule.commands, emptyText: "No commands. A rule needs at least one")
                }
            }
            Section("Running apps it matches") {
                let matching = model.knownApps.filter { app in
                    model.runningAppIds.contains(app.appId) &&
                        rule.matches(WindowFacts(appId: app.appId, appName: app.name, title: "", workspace: "")) == true
                }
                if rule.commandCondition != nil {
                    Text("Command conditions can't be checked here").foregroundStyle(.secondary)
                } else if !rule.windowTitleRegexSubstring.isEmpty {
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
            get: { rule.commandCondition != nil },
            set: { rule.commandCondition = $0 ? "true" : nil },
        )
    }

    private var placementChoice: Binding<String> {
        Binding(
            get: { rule.placementCommand },
            set: { rule.setPlacementCommand($0) },
        )
    }

    private var workspaceChoice: Binding<String> {
        Binding(
            get: { rule.commands.lazy.compactMap(workspaceOfMoveCommand).first ?? "" },
            set: { rule.setWorkspace($0.isEmpty ? nil : $0) },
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
