import AppKit
import Common
import SwiftUI

struct WindowsSection: View {
    @ObservedObject var model: SettingsModel
    @State private var selection: OpaqueWindowId? = nil
    @State private var ruleSheetWindow: LiveWindow? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Windows").font(.title2).bold()
                    Text("Every window AeroSpace manages right now. Select one to change it, or to make a rule for windows like it.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task.startUnstructured { await model.refreshWindows() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 12)

            Table(model.liveWindows, selection: $selection) {
                TableColumn("App") { window in
                    HStack(spacing: 4) {
                        if window.isFocused { Image(systemName: "scope").foregroundStyle(.tint).help("Focused") }
                        Text(window.appName)
                    }
                }
                .width(min: 120, ideal: 150)
                TableColumn("Title") { window in Text(window.title).lineLimit(1).help(window.title) }
                TableColumn("Workspace") { window in Text(window.workspace) }
                    .width(min: 70, ideal: 80, max: 100)
                TableColumn("State") { window in
                    HStack(spacing: 4) {
                        Text(window.state)
                        if window.isSticky { Tag("Sticky", .purple) }
                        if window.isScratchpad { Tag("Scratchpad", .teal) }
                    }
                }
                .width(min: 120, ideal: 170)
            }
            .frame(minHeight: 180)

            if let window = model.liveWindows.first(where: { $0.id == selection }) {
                Divider()
                ScrollView {
                    WindowDetails(model: model, window: window) {
                        ruleSheetWindow = window
                    }
                    .padding(20)
                }
                .frame(height: 300)
            } else {
                Text("Select a window to see its details")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(20)
            }
        }
        .sheet(item: $ruleSheetWindow) { window in
            RuleFromWindowSheet(model: model, window: window)
        }
        .onAppear { model.refreshEnvironment() }
    }
}

private struct WindowDetails: View {
    @ObservedObject var model: SettingsModel
    let window: LiveWindow
    let createRule: () -> Void
    @State private var actionProblem: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(window.appName) — \(window.title.isEmpty ? "Untitled" : window.title)").font(.headline).textSelection(.enabled)
                Text("App ID: \(window.appId)   Window ID: \(window.id.description)")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }

            HStack {
                Button(window.isFloating ? "Tile" : "Float") {
                    run(window.isFloating ? "layout tiling" : "layout floating")
                }
                Button(window.isSticky ? "Unstick" : "Make Sticky") { run(window.isSticky ? "sticky off" : "sticky on") }
                    .help("A sticky window floats and stays visible on every workspace of its monitor")
                Menu("Move to Workspace") {
                    ForEach(model.workspaceNames, id: \.self) { name in
                        Button(name) { run("move-node-to-workspace \(name)") }
                    }
                }
                .fixedSize()
                Button("Focus") { run("focus --window-id \(window.id.description)") }
                Spacer()
                Button("Create Rule for Windows Like This…", action: createRule)
                    .buttonStyle(.borderedProminent)
            }
            if let actionProblem {
                Text(actionProblem).foregroundStyle(.red).font(.callout)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("App rules for this window").font(.headline)
                Text("Rules run once, when a window first appears. The title then may differ from the current one.")
                    .font(.caption).foregroundStyle(.secondary)
                let rules = model.doc.rules
                let verdicts = ruleVerdicts(rules, window.facts)
                let relevant = Array(zip(rules.indices, verdicts)).filter { $0.1 != .noMatch }
                if relevant.isEmpty {
                    Text("No rule matches this window").foregroundStyle(.secondary)
                }
                ForEach(relevant, id: \.0) { index, verdict in
                    HStack(alignment: .firstTextBaseline) {
                        switch verdict {
                            case .runs: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("Runs")
                            case .shadowed: Image(systemName: "minus.circle").foregroundStyle(.secondary)
                            .help("Matches, but an earlier rule stops the checks")
                            case .unknown: Image(systemName: "questionmark.circle").foregroundStyle(.orange)
                            .help("The condition is a command. It can't be checked here")
                            case .noMatch: EmptyView()
                        }
                        Text("Rule \(index + 1): \(rules[index].conditionSummary)")
                        Text("→ \(rules[index].commands.joined(separator: ", "))").foregroundStyle(.secondary)
                        Spacer()
                        Button("Edit") {
                            model.selectedRuleIndex = index
                            model.section = .rules
                        }
                        .buttonStyle(.link)
                    }
                }
            }
        }
    }

    private func run(_ command: String) {
        Task.startUnstructured {
            actionProblem = await model.run(command, windowId: window.id)
        }
    }
}

private struct RuleFromWindowSheet: View {
    @ObservedObject var model: SettingsModel
    let window: LiveWindow
    @Environment(\.dismiss) private var dismiss
    @State private var matchApp = true
    @State private var matchTitle = false
    @State private var titlePattern = ""
    @State private var layout = LayoutChoice.unchanged
    @State private var sticky = false
    @State private var workspace = ""
    @State private var checkFurther = false
    @State private var atTop = true
    @State private var applyNow = true

    enum LayoutChoice: String, CaseIterable, Identifiable {
        case unchanged = "Don't change", floating = "Float", tiling = "Tile"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section("Which windows") {
                    Toggle("App is \(window.appName) (\(window.appId))", isOn: $matchApp)
                    Toggle("Title contains", isOn: $matchTitle)
                    if matchTitle {
                        TextField("Regular expression", text: $titlePattern)
                            .font(.system(.body, design: .monospaced))
                        Text("Shorten it to the part that's always in the title, e.g. 'Meeting'. Case doesn't matter.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("What to do") {
                    Picker("Layout", selection: $layout) {
                        ForEach(LayoutChoice.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Toggle("Make sticky (visible on every workspace of its monitor)", isOn: $sticky)
                    Picker("Move to workspace", selection: $workspace) {
                        Text("Don't move").tag("")
                        ForEach(model.workspaceNames, id: \.self) { Text($0).tag($0) }
                    }
                }
                Section("Order") {
                    Picker("Position", selection: $atTop) {
                        Text("First (wins over the existing rules)").tag(true)
                        Text("Last").tag(false)
                    }
                    Toggle("Also run the rules below it that match", isOn: $checkFurther)
                    Toggle("Apply to this window now", isOn: $applyNow)
                }
                Section("Result") {
                    Text(ruleToml).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Rule") { addRule() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(rule.commands.isEmpty || (!matchApp && !(matchTitle && !titlePattern.isEmpty)))
            }
            .padding()
        }
        .frame(width: 560, height: 640)
        .onAppear { titlePattern = NSRegularExpression.escapedPattern(for: window.title) }
    }

    private var rule: WindowRuleDraft {
        var rule = WindowRuleDraft()
        if matchApp { rule.appId = window.appId }
        if matchTitle { rule.windowTitleRegexSubstring = titlePattern }
        switch layout {
            case .unchanged: break
            case .floating: rule.commands.append("layout floating")
            case .tiling: rule.commands.append("layout tiling")
        }
        if sticky { rule.commands.append("sticky on") }
        if !workspace.isEmpty { rule.commands.append("move-node-to-workspace \(workspace)") }
        rule.checkFurtherCallbacks = checkFurther
        return rule
    }

    private var ruleToml: String {
        writeConfigToml(["on-window-detected": .array([.dict(rule.json)])])
            .split(separator: "\n").filter { !$0.hasPrefix("#") }.joined(separator: "\n")
    }

    private func addRule() {
        let rule = rule
        var rules = model.doc.rules
        rules.insert(rule, at: atTop ? 0 : rules.count)
        model.doc.rules = rules
        model.selectedRuleIndex = atTop ? 0 : rules.count - 1
        if applyNow {
            let commands = rule.commands
            Task.startUnstructured {
                for command in commands { await model.run(command, windowId: window.id) }
            }
        }
        dismiss()
    }
}

struct Tag: View {
    let text: String
    let color: Color

    init(_ text: String, _ color: Color) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }
}
