import AppKit
import Common
import SwiftUI

struct AppsPane: View {
    @ObservedObject var model: SettingsModel
    @State private var selectedAppId: String? = nil
    /// Apps added with +, shown until they're configured
    @State private var addedAppIds: [String] = []
    @State private var showAppPicker = false
    @State private var showAllRules = false

    private var apps: [AppIdentity] {
        var result = model.doc.configuredApps(knownApps: model.knownApps)
        for appId in addedAppIds where !result.contains(where: { $0.appId == appId }) { result.append(model.app(appId)) }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        let apps = apps
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    PaneHeader(title: "Apps", subtitle: "Choose where each app opens and how its windows behave.")
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 108, maximum: 140), spacing: 10)], spacing: 10) {
                        ForEach(apps) { app in
                            AppTile(
                                model: model,
                                app: app,
                                isSelected: app.appId == selectedAppId,
                            ) { select(app.appId) }
                                .contextMenu {
                                    Button("Reset to Default") { reset(app) }
                                }
                        }
                        AddAppTile { showAppPicker = true }
                            .popover(isPresented: $showAppPicker, arrowEdge: .bottom) {
                                AppPicker(model: model, excluded: Set(apps.map(\.appId))) { app in
                                    showAppPicker = false
                                    if !addedAppIds.contains(app.appId) { addedAppIds.append(app.appId) }
                                    select(app.appId)
                                }
                            }
                    }
                    EveryOtherAppCard(model: model)
                    rulesFooter
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
            .frame(minWidth: 360, maxWidth: .infinity)
            Divider()
            Group {
                if let appId = selectedAppId {
                    AppDetail(model: model, app: model.app(appId))
                        .id(appId)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "square.grid.2x2").font(.system(size: 34, weight: .light)).foregroundStyle(.tertiary)
                        Text("Select an app").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: 330)
        }
        .onAppear {
            model.refreshEnvironment()
            if selectedAppId == nil { selectedAppId = apps.first?.appId }
        }
        .sheet(isPresented: $showAllRules) { AllRulesSheet(model: model) }
    }

    @ViewBuilder private var rulesFooter: some View {
        let others = model.doc.otherRuleIndices(knownApps: model.knownApps).count
        HStack {
            Text(others == 0
                ? "Behind the scenes, these settings are window rules in your config."
                : "\(others) more rule\(others == 1 ? "" : "s") apply to some windows, e.g. by workspace or with a command.")
                .font(.callout).foregroundStyle(.secondary)
            Spacer()
            Button("All Rules…") { showAllRules = true }
        }
    }

    private func select(_ appId: String) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { selectedAppId = appId }
    }

    private func reset(_ app: AppIdentity) {
        model.doc.resetApp(app, knownApps: model.knownApps)
        addedAppIds.removeAll { $0 == app.appId }
    }
}

private struct AppTile: View {
    @ObservedObject var model: SettingsModel
    let app: AppIdentity
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let behavior = model.doc.behavior(of: app)
        let pill = summary(behavior)
        VStack(spacing: 7) {
            Image(nsImage: model.icon(app.appId))
                .resizable()
                .interpolation(.high)
                .frame(width: 52, height: 52)
                .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
                .scaleEffect(isHovered ? 1.05 : 1)
            Text(app.name)
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
            Text(pill.text)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .foregroundStyle(pill.color)
                .background(Capsule().fill(pill.color.opacity(0.14)))
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.13) : Color.primary.opacity(isHovered ? 0.06 : 0.03)),
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isSelected ? Color.accentColor.opacity(0.55) : .clear, lineWidth: 1.5),
        )
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .opacity(isInstalled ? 1 : 0.55)
        .onHover { hovering in withAnimation(.easeOut(duration: 0.12)) { isHovered = hovering } }
        .onTapGesture(perform: action)
        .help(isInstalled ? app.appId : "\(app.appId) isn't installed")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(app.name), \(pill.text)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, action)
    }

    private var isInstalled: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.appId) != nil }

    private func summary(_ behavior: AppBehavior) -> (text: String, color: Color) {
        let workspace = behavior.workspace.map { " · \($0)" } ?? ""
        switch behavior.layout {
            case .popup:
                let key = model.doc.scratchpadName(appId: app.appId).flatMap { model.doc.scratchpadKey($0) }
                return ("Pop-up" + (key.map { " " + prettyKey($0) } ?? ""), .teal)
            case .float: return ("Floats" + workspace, .blue)
            case .tile: return ("Tiles" + workspace, .secondary)
        }
    }
}

private struct AddAppTile: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        VStack(spacing: 7) {
            Image(systemName: "plus")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 52, height: 52)
                .background(Circle().fill(Color.primary.opacity(0.06)))
            Text("Add App").font(.callout.weight(.medium)).foregroundStyle(.secondary)
            Text(" ").font(.caption).padding(.vertical, 2.5)
        }
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(isHovered ? 0.3 : 0.15), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3])),
        )
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onHover { isHovered = $0 }
        .onTapGesture(perform: action)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Add App")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, action)
    }
}

/// Picks an installed or running app
struct AppPicker: View {
    @ObservedObject var model: SettingsModel
    let excluded: Set<String>
    let onPick: (AppIdentity) -> Void
    @State private var search = ""

    var body: some View {
        VStack(spacing: 0) {
            TextField("Search apps", text: $search)
                .textFieldStyle(.roundedBorder)
                .padding(10)
            List(filtered) { app in
                Button {
                    onPick(app)
                } label: {
                    HStack(spacing: 8) {
                        Image(nsImage: model.icon(app.appId)).resizable().frame(width: 22, height: 22)
                        Text(app.name)
                        Spacer()
                        if model.runningAppIds.contains(app.appId) {
                            Text("Running").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
        }
        .frame(width: 300, height: 380)
    }

    private var filtered: [AppIdentity] {
        let query = search.trimmingCharacters(in: .whitespaces)
        return model.knownApps
            .filter { !excluded.contains($0.appId) }
            .filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.appId.localizedCaseInsensitiveContains(query) }
            .sorted { (model.runningAppIds.contains($0.appId) ? 0 : 1, $0.name) < (model.runningAppIds.contains($1.appId) ? 0 : 1, $1.name) }
    }
}

private struct EveryOtherAppCard: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        HStack(spacing: 12) {
            IconBadge(systemImage: "square.grid.3x3.square", color: .gray, size: 30)
            RowLabel(title: "Every other app", detail: "How windows of apps without settings of their own open")
            Spacer()
            Picker("Every other app", selection: model.binding({ $0.everyOtherAppFloats }, { $0.setEveryOtherAppFloats($1) })) {
                Text("Tile").tag(false)
                Text("Float").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.04)))
    }
}

private struct AppDetail: View {
    @ObservedObject var model: SettingsModel
    let app: AppIdentity
    @State private var showExceptions = false
    @State private var shortcutProblem: String? = nil

    var body: some View {
        let behavior = model.doc.behavior(of: app)
        Form {
            Section {
                HStack(spacing: 12) {
                    Image(nsImage: model.icon(app.appId)).resizable().interpolation(.high).frame(width: 56, height: 56)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.name).font(.title3.weight(.semibold)).lineLimit(2)
                        Text(status).font(.callout).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }
            Section {
                Picker("Windows", selection: layoutBinding) {
                    Text("Tile").tag(AppBehavior.Layout.tile)
                    Text("Float").tag(AppBehavior.Layout.float)
                    Text("Pop-up").tag(AppBehavior.Layout.popup)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text(layoutHint(behavior)).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if behavior.layout == .tile {
                    Picker(selection: model.binding({ $0.behavior(of: app).otherWindowsTile }, { $0.setOtherWindowsTile($1, of: app) })) {
                        Text("Float").tag(false)
                        Text("Tile like the main window").tag(true)
                    } label: {
                        RowLabel(
                            title: "Other windows",
                            detail: behavior.otherWindowsTile
                                ? "A second window takes a tile too."
                                : "A second window, like an email you're writing, floats over the tiles at its own size.",
                        )
                    }
                }
            } header: {
                Text("Windows")
            }
            if behavior.layout == .popup, let name = model.doc.scratchpadName(appId: app.appId) {
                popupSection(name)
            } else {
                Section("Opens on") {
                    FlowLayout(spacing: 6) {
                        ForEach(model.workspaceNames, id: \.self) { workspace in
                            Chip(title: workspace, isSelected: behavior.workspace == workspace) { setWorkspace(workspace) }
                        }
                        Chip(title: "Current workspace", isSelected: behavior.workspace == nil, isWide: true) { setWorkspace(nil) }
                    }
                    .padding(.vertical, 2)
                }
                Section {
                    Toggle(isOn: model.binding({ $0.behavior(of: app).alwaysSticky }, { $0.setAlwaysSticky($1, of: app, knownApps: model.knownApps) })) {
                        RowLabel(title: "On every workspace", detail: "Its windows float and stay visible when you switch workspaces")
                    }
                    Toggle(isOn: model.binding({ $0.behavior(of: app).callsFollow }, { $0.setCallsFollow($1, of: app) })) {
                        RowLabel(title: "Calls follow me", detail: "Meeting and call windows float in the bottom-right corner, on every workspace")
                    }
                }
            }
            Section {
                Button("Exceptions for Some Windows…") { showExceptions = true }
                if model.doc.hasOwnSettings(app, knownApps: model.knownApps) {
                    Button("Reset to Default", role: .destructive) {
                        model.doc.resetApp(app, knownApps: model.knownApps)
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    let count = model.doc.exceptionIndices(app).count
                    if count > 0 {
                        Text("\(count) exception\(count == 1 ? "" : "s"), by window title")
                    }
                    if let shared = model.doc.sharedRuleName(app, knownApps: model.knownApps) {
                        Text("A rule for every app named like “\(shared)” applies too. Edit it in All Rules.")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .animation(.easeInOut(duration: 0.2), value: behavior)
        .sheet(isPresented: $showExceptions) { ExceptionsSheet(model: model, app: app) }
    }

    @ViewBuilder private func popupSection(_ name: String) -> some View {
        Section {
            PercentSlider(title: "Width", value: scratchpadBinding(name, \.widthPercent))
            PercentSlider(title: "Height", value: scratchpadBinding(name, \.heightPercent))
            LabeledContent("Shortcut") {
                KeyRecorder(model: model, notation: model.doc.scratchpadKey(name) ?? "", placeholder: "Add Shortcut") { key in
                    shortcutProblem = model.doc.setScratchpadKey(name, key)
                }
            }
            if let shortcutProblem { Text(shortcutProblem).font(.caption).foregroundStyle(.red) }
        } header: {
            Text("Pop-up")
        } footer: {
            Text("Opening the app in any other way shows it too, e.g. from the Dock or with another app's hotkey.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var status: String {
        let count = model.windowCounts[app.appId] ?? 0
        if count > 0 { return "\(count) window\(count == 1 ? "" : "s") open" }
        if model.runningAppIds.contains(app.appId) { return "Running" }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.appId) == nil ? "Not installed" : "Not running"
    }

    private var layoutBinding: Binding<AppBehavior.Layout> {
        model.binding({ $0.behavior(of: app).layout }, { $0.setLayout($1, of: app, knownApps: model.knownApps) })
    }

    private func setWorkspace(_ workspace: String?) {
        model.doc.setWorkspace(workspace, of: app, knownApps: model.knownApps)
    }

    private func layoutHint(_ behavior: AppBehavior) -> String {
        let isDefault = !behavior.hasOwnLayout && behavior.layout == (model.doc.everyOtherAppFloats ? .float : .tile)
        let suffix = isDefault ? " Same as every other app." : ""
        return switch behavior.layout {
            case .tile: "Arranged side by side with other windows." + suffix
            case .float: "Opens as a free window you can move anywhere." + suffix
            case .popup: "Hidden until you call it. Then it shows up in the middle of the screen, and hides again when you click away."
        }
    }

    private func scratchpadBinding(_ name: String, _ keyPath: WritableKeyPath<Scratchpad, Int>) -> Binding<Double> {
        model.binding(
            { Double($0.scratchpads.first { $0.name == name }?.scratchpad[keyPath: keyPath] ?? 0) },
            { doc, value in
                guard var scratchpad = doc.scratchpads.first(where: { $0.name == name })?.scratchpad else { return }
                scratchpad[keyPath: keyPath] = Int(value)
                doc.setScratchpad(name, scratchpad)
            },
        )
    }
}

struct PercentSlider: View {
    let title: String
    @Binding var value: Double

    var body: some View {
        LabeledContent(title) {
            HStack {
                Slider(value: $value, in: 20 ... 100, step: 5)
                Text("\(Int(value))%").monospacedDigit().foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
            }
        }
    }
}

extension ConfigDocument {
    /// The main-mode shortcut that shows the scratchpad
    func scratchpadKey(_ name: String) -> String? {
        bindings(mode: mainModeId).first { $0.commands == ["scratchpad \(name)"] }?.key
    }

    /// Returns a problem, if any
    mutating func setScratchpadKey(_ name: String, _ key: String) -> String? {
        if let existing = bindings(mode: mainModeId).first(where: { $0.key == key }), existing.commands != ["scratchpad \(name)"] {
            return "\(prettyKey(key)) is already used for: \(existing.commands.joined(separator: ", "))"
        }
        if let old = scratchpadKey(name) { removeBinding(mode: mainModeId, key: old) }
        setBinding(mode: mainModeId, key: key, commands: ["scratchpad \(name)"])
        return nil
    }
}

/// Rules for some windows of an app, by title
private struct ExceptionsSheet: View {
    @ObservedObject var model: SettingsModel
    let app: AppIdentity
    @Environment(\.dismiss) private var dismiss
    @State private var newTitle = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: model.icon(app.appId)).resizable().frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Exceptions for \(app.name)").font(.title3.weight(.semibold))
                    Text("Windows whose title contains some text can open differently, e.g. a meeting window.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(20)
            Form {
                ForEach(model.doc.exceptionIndices(app), id: \.self) { index in
                    ExceptionEditor(
                        model: model,
                        index: index,
                        isShared: model.doc.isShared(index, app, model.knownApps),
                    )
                }
                Section("New exception") {
                    HStack {
                        TextField("Window title contains", text: $newTitle, prompt: Text("e.g. Meeting"))
                            .onSubmit(add)
                        Button("Add", action: add)
                            .disabled(newTitle.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 560, height: 560)
    }

    private func add() {
        let title = newTitle.trimmingCharacters(in: .whitespaces)
        if title.isEmpty { return }
        var rule = WindowRuleDraft()
        rule.appId = app.appId
        rule.windowTitleRegexSubstring = title
        rule.commands = ["layout floating"]
        var rules = model.doc.rules
        // Before the app's own rule, so that it wins over it
        rules.insert(rule, at: model.doc.appRuleIndex(app) ?? rules.firstIndex(where: \.isEveryWindowRule) ?? rules.count)
        model.doc.rules = rules
        newTitle = ""
    }
}

private struct ExceptionEditor: View {
    @ObservedObject var model: SettingsModel
    let index: Int
    /// About other apps too. It's edited in All Rules, so that those apps aren't changed by accident
    let isShared: Bool
    @State private var title = ""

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
        Section {
            Group {
                TextField("Title contains", text: $title)
                    .onChangeCompat(of: title) { if !$0.isEmpty { rule.wrappedValue.windowTitleRegexSubstring = $0 } }
                Picker("Windows", selection: commandChoice(["layout floating", "layout tiling"])) {
                    Text("Don't change").tag("")
                    Text("Tile").tag("layout tiling")
                    Text("Float").tag("layout floating")
                }
                Toggle("On every workspace", isOn: Binding(
                    get: { rule.wrappedValue.commands.contains("sticky on") },
                    set: { isOn in
                        rule.wrappedValue.commands.removeAll { $0 == "sticky on" }
                        if isOn { rule.wrappedValue.commands.append("sticky on") }
                    },
                ))
                Picker("Opens on", selection: workspaceChoice) {
                    Text("Don't change").tag("")
                    ForEach(model.workspaceNames, id: \.self) { Text("Workspace \($0)").tag($0) }
                }
                HStack {
                    Spacer()
                    Button("Remove Exception", role: .destructive) {
                        var rules = model.doc.rules
                        if rules.indices.contains(index) { rules.remove(at: index) }
                        model.doc.rules = rules
                    }
                }
            }
            .disabled(isShared)
        } header: {
            Text("Windows named “\(rule.wrappedValue.windowTitleRegexSubstring)”")
        } footer: {
            if isShared {
                Text("This exception is about other apps too (“\(rule.wrappedValue.appNameRegexSubstring)”). Change it in All Rules.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { title = rule.wrappedValue.windowTitleRegexSubstring }
        // Another rule is shown at this index after a removal or an undo
        .onChangeCompat(of: rule.wrappedValue.windowTitleRegexSubstring) { if $0 != title && !title.isEmpty { title = $0 } }
    }

    private func commandChoice(_ options: [String]) -> Binding<String> {
        Binding(
            get: { rule.wrappedValue.commands.first { options.contains($0) } ?? "" },
            set: { newValue in
                rule.wrappedValue.commands.removeAll { options.contains($0) }
                if !newValue.isEmpty { rule.wrappedValue.commands.insert(newValue, at: 0) }
                if rule.wrappedValue.commands.isEmpty { rule.wrappedValue.commands = ["layout floating"] }
            },
        )
    }

    private var workspaceChoice: Binding<String> {
        Binding(
            get: { rule.wrappedValue.commands.lazy.compactMap(workspaceOfMoveCommand).first ?? "" },
            set: { newValue in
                rule.wrappedValue.commands.removeAll { workspaceOfMoveCommand($0) != nil }
                if !newValue.isEmpty { rule.wrappedValue.commands.append("move-node-to-workspace \(newValue)") }
                if rule.wrappedValue.commands.isEmpty { rule.wrappedValue.commands = ["layout floating"] }
            },
        )
    }
}

/// Lays out its children in rows, wrapping like text
struct FlowLayout: SwiftUI.Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache _: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews)
        let width = rows.lazy.map { $0.last.map { $0.x + $0.size.width } ?? 0 }.max() ?? 0
        let height = rows.last?.first.map { $0.y + rows.last!.map(\.size.height).max()! } ?? 0
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache _: inout ()) {
        var index = 0
        for row in arrange(width: bounds.width, subviews) {
            for item in row {
                subviews[index].place(at: CGPoint(x: bounds.minX + item.x, y: bounds.minY + item.y), proposal: ProposedViewSize(item.size))
                index += 1
            }
        }
    }

    private func arrange(width: CGFloat, _ subviews: LayoutSubviews) -> [[(x: CGFloat, y: CGFloat, size: CGSize)]] {
        var rows: [[(x: CGFloat, y: CGFloat, size: CGSize)]] = [[]]
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                rows.append([])
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            rows[rows.count - 1].append((x, y, size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return rows
    }
}
