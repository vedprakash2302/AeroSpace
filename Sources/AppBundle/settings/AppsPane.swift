import AppKit
import Common
import SwiftUI

private enum AppsFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case shortcuts = "Shortcuts"
    case tiled = "Tiled"
    case floating = "Floating"
    case popup = "Pop-up"

    var id: String { rawValue }
}

struct AppsPane: View {
    @ObservedObject var model: SettingsModel
    /// Apps added with +, kept visible until configured
    @State private var addedAppIds: [String] = []
    @State private var filter: AppsFilter = .all
    @State private var search = ""
    @State private var showAppPicker = false
    @State private var showAllRules = false
    @State private var exceptionsApp: AppIdentity? = nil

    private var allApps: [AppIdentity] {
        var result = model.doc.configuredApps(knownApps: model.knownApps)
        for appId in addedAppIds where !result.contains(where: { $0.appId == appId }) {
            result.append(model.app(appId))
        }
        if let highlighted = model.highlightedAppId, !result.contains(where: { $0.appId == highlighted }) {
            result.append(model.app(highlighted))
        }
        return result.sorted { lhs, rhs in
            let lHasKey = model.doc.appShortcutKey(for: lhs) != nil
            let rHasKey = model.doc.appShortcutKey(for: rhs) != nil
            if lHasKey != rHasKey { return lHasKey }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private var filteredApps: [AppIdentity] {
        let query = search.trimmingCharacters(in: .whitespaces)
        return allApps.filter { app in
            let behavior = model.doc.behavior(of: app)
            let matchesFilter: Bool = switch filter {
                case .all: true
                case .shortcuts: model.doc.appShortcutKey(for: app) != nil
                case .tiled: behavior.layout == .tile
                case .floating: behavior.layout == .float
                case .popup: behavior.layout == .popup
            }
            if !matchesFilter { return false }
            if query.isEmpty { return true }
            return app.name.localizedCaseInsensitiveContains(query) || app.appId.localizedCaseInsensitiveContains(query)
        }
    }

    private var visibleFilters: [AppsFilter] {
        let hasPopup = allApps.contains { model.doc.behavior(of: $0).layout == .popup }
        return hasPopup ? AppsFilter.allCases : AppsFilter.allCases.filter { $0 != .popup }
    }

    var body: some View {
        let apps = filteredApps
        VStack(spacing: 0) {
            PaneHeaderBar(
                title: "Apps",
                subtitle: "Placement, home workspace, and jump shortcut — all in one row.",
            ) {
                Button {
                    showAppPicker = true
                } label: {
                    Label("Add App", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .popover(isPresented: $showAppPicker, arrowEdge: .bottom) {
                    AppPicker(model: model, excluded: Set(allApps.map(\.appId))) { picked in
                        showAppPicker = false
                        if !addedAppIds.contains(picked.appId) { addedAppIds.append(picked.appId) }
                        filter = .all
                        search = ""
                        model.highlightedAppId = picked.appId
                    }
                }
            }

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        filterToolbar

                        if apps.isEmpty {
                            emptyState
                        } else {
                            appsTable(apps)
                        }

                        EveryOtherAppBar(model: model)
                        footerBar
                    }
                    .padding(20)
                }
                .onChangeCompat(of: model.highlightedAppId) { target in
                    guard let target else { return }
                    withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(target, anchor: .center) }
                }
            }
        }
        .onAppear {
            model.refreshEnvironment()
        }
        .sheet(isPresented: $showAllRules) { AllRulesSheet(model: model) }
        .sheet(item: $exceptionsApp) { app in ExceptionsSheet(model: model, app: app) }
    }

    private var filterToolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                ForEach(visibleFilters) { tab in
                    Button {
                        withAnimation(.easeOut(duration: 0.14)) { filter = tab }
                    } label: {
                        Text(tab.rawValue)
                            .font(.callout.weight(filter == tab ? .semibold : .regular))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .foregroundStyle(filter == tab ? .primary : .secondary)
                            .background(
                                Capsule().fill(filter == tab ? Color.primary.opacity(0.1) : .clear),
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer(minLength: 8)
            TextField("Filter", text: $search, prompt: Text("Filter apps"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 190)
        }
    }

    private func appsTable(_ apps: [AppIdentity]) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("APP")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("PLACEMENT")
                    .frame(width: 174, alignment: .leading)
                Text("WHERE")
                    .frame(width: 96, alignment: .leading)
                Text("SHORTCUT")
                    .frame(width: 126, alignment: .trailing)
                Color.clear.frame(width: 24, height: 1)
            }
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.035))

            Divider().opacity(0.6)

            ForEach(Array(apps.enumerated()), id: \.element.appId) { index, app in
                AppRow(
                    model: model,
                    app: app,
                    isHighlighted: model.highlightedAppId == app.appId,
                    onOpenExceptions: { exceptionsApp = app },
                    onReset: {
                        model.doc.resetApp(app, knownApps: model.knownApps)
                        addedAppIds.removeAll { $0 == app.appId }
                        if model.highlightedAppId == app.appId { model.highlightedAppId = nil }
                    },
                )
                .id(app.appId)
                if index < apps.count - 1 {
                    Divider().opacity(0.45).padding(.leading, 50)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.6)),
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75),
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tertiary)
            Text(search.isEmpty ? "No apps in this view" : "No apps match “\(search)”")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            if filter == .shortcuts {
                Text("Click + Shortcut on any app to switch directly to it in ~15 ms without hiding on a second press.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.025)),
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75),
        )
    }

    private var footerBar: some View {
        let others = model.doc.otherRuleIndices(knownApps: model.knownApps).count
        return HStack(spacing: 8) {
            Text("Tile = workspace layout · Float = free (or pinned to all) · Pop-up = quick overlay, hides on click away")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button(others == 0 ? "All Rules…" : "All Rules (\(others) more)…") {
                showAllRules = true
            }
            .buttonStyle(.link)
            .font(.caption)
        }
    }
}

private struct AppRow: View {
    @ObservedObject var model: SettingsModel
    let app: AppIdentity
    let isHighlighted: Bool
    let onOpenExceptions: () -> Void
    let onReset: () -> Void

    @State private var isHovered = false
    @State private var showPopupSize = false

    var body: some View {
        let behavior = model.doc.behavior(of: app)
        let shortcut = model.doc.appShortcutKey(for: app) ?? ""

        HStack(spacing: 10) {
            // 1. App identity
            HStack(spacing: 10) {
                Image(nsImage: model.icon(app.appId))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 28, height: 28)
                    .opacity(isInstalled ? 1 : 0.55)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(app.name)
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if model.runningAppIds.contains(app.appId) {
                            Circle()
                                .fill(Color.green.opacity(0.85))
                                .frame(width: 5.5, height: 5.5)
                                .help("Running")
                        }
                    }
                    Text(statusLine(behavior: behavior, hasShortcut: !shortcut.isEmpty))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(isInstalled ? app.appId : "\(app.appId) isn't installed")

            // 2. Placement (Tile | Float | Pop-up)
            Picker("Placement", selection: layoutBinding) {
                Text("Tile").tag(AppBehavior.Layout.tile)
                Text("Float").tag(AppBehavior.Layout.float)
                Text("Pop-up").tag(AppBehavior.Layout.popup)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 174)
            .help(placementHelp(behavior.layout))

            // 3. Where (adapts cleanly to Tile, Float, or Pop-up)
            whereControl(behavior: behavior)
                .frame(width: 96, alignment: .leading)

            // 4. Jump / Pop-up Shortcut (focus-app or scratchpad)
            KeyRecorder(
                model: model,
                notation: shortcut,
                placeholder: "+ Shortcut",
                onClear: { _ = model.doc.setAppShortcutKey(nil, for: app) },
                conflictDescription: { candidate in
                    guard let existing = model.doc.bindingConflict(for: candidate, ignoringKey: shortcut.isEmpty ? nil : shortcut) else {
                        return nil
                    }
                    return model.describeBinding(existing)
                },
            ) { recorded in
                _ = model.doc.setAppShortcutKey(recorded, for: app, replaceConflict: true)
            }
            .frame(width: 126, alignment: .trailing)

            // 5. Overflow menu for rare extras
            Menu {
                if behavior.layout == .tile {
                    Toggle("Tile extra windows too", isOn: model.binding(
                        { $0.behavior(of: app).otherWindowsTile },
                        { $0.setOtherWindowsTile($1, of: app) },
                    ))
                    Divider()
                }
                if behavior.layout == .popup {
                    Button("Overlay Size…") { showPopupSize = true }
                    Divider()
                } else {
                    let exCount = model.doc.exceptionIndices(app).count
                    Button(exCount > 0 ? "Title Exceptions (\(exCount))…" : "Title Exceptions…") {
                        onOpenExceptions()
                    }
                    Divider()
                }
                if let shared = model.doc.sharedRuleName(app, knownApps: model.knownApps) {
                    Text("Shared rule: “\(shared)”")
                }
                Button("Reset to Default", role: .destructive, action: onReset)
                    .disabled(!model.doc.hasOwnSettings(app, knownApps: model.knownApps))
            } label: {
                Image(systemName: "ellipsis")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 24)
            .help("More options for \(app.name)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(rowBackground)
        .onHover { isHovered = $0 }
    }

    private var rowBackground: Color {
        if isHighlighted { return Color.accentColor.opacity(0.09) }
        if isHovered { return Color.primary.opacity(0.025) }
        return .clear
    }

    @ViewBuilder
    private func whereControl(behavior: AppBehavior) -> some View {
        switch behavior.layout {
            case .popup:
                if let name = model.doc.scratchpadName(appId: app.appId),
                   let pad = model.doc.scratchpads.first(where: { $0.name == name })?.scratchpad
                {
                    Button {
                        showPopupSize = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "rectangle.center.inset.filled")
                                .font(.caption2)
                                .foregroundStyle(.teal)
                            Text("\(pad.widthPercent)×\(pad.heightPercent)%")
                                .font(.caption.weight(.medium))
                                .monospacedDigit()
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.teal.opacity(0.12)))
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("Click to adjust Pop-up overlay size")
                    .popover(isPresented: $showPopupSize, arrowEdge: .bottom) {
                        PopupSizePopover(model: model, scratchpadName: name, appName: app.name)
                    }
                }
            case .tile:
                Menu {
                    Button {
                        model.doc.setWorkspace(nil, of: app, knownApps: model.knownApps)
                    } label: {
                        menuCheck("Current workspace", checked: behavior.workspace == nil)
                    }
                    Divider()
                    ForEach(model.workspaceNames, id: \.self) { ws in
                        Button {
                            model.doc.setWorkspace(ws, of: app, knownApps: model.knownApps)
                        } label: {
                            menuCheck("Workspace \(ws)", checked: behavior.workspace == ws)
                        }
                    }
                } label: {
                    Text(behavior.workspace.map { "WS \($0)" } ?? "Any")
                        .font(.caption.weight(behavior.workspace == nil ? .regular : .semibold))
                        .monospacedDigit()
                        .foregroundStyle(behavior.workspace == nil ? .secondary : .primary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.visible)
                .controlSize(.small)
                .fixedSize()
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(wherePillBackground(tint: nil))
                .help("Workspace where \(app.name) opens")
            case .float:
                Menu {
                    Button {
                        model.doc.setAlwaysSticky(false, of: app, knownApps: model.knownApps)
                        model.doc.setWorkspace(nil, of: app, knownApps: model.knownApps)
                    } label: {
                        menuCheck("Current workspace", checked: !behavior.alwaysSticky && behavior.workspace == nil)
                    }
                    ForEach(model.workspaceNames, id: \.self) { ws in
                        Button {
                            model.doc.setAlwaysSticky(false, of: app, knownApps: model.knownApps)
                            model.doc.setWorkspace(ws, of: app, knownApps: model.knownApps)
                        } label: {
                            menuCheck("Workspace \(ws)", checked: !behavior.alwaysSticky && behavior.workspace == ws)
                        }
                    }
                    Divider()
                    Button {
                        model.doc.setAlwaysSticky(true, of: app, knownApps: model.knownApps)
                    } label: {
                        menuCheck("All workspaces (Pinned)", checked: behavior.alwaysSticky)
                    }
                } label: {
                    if behavior.alwaysSticky {
                        Label("All", systemImage: "pin.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    } else {
                        Text(behavior.workspace.map { "WS \($0)" } ?? "Any")
                            .font(.caption.weight(behavior.workspace == nil ? .regular : .semibold))
                            .monospacedDigit()
                            .foregroundStyle(behavior.workspace == nil ? .secondary : .primary)
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.visible)
                .controlSize(.small)
                .fixedSize()
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(wherePillBackground(tint: behavior.alwaysSticky ? .accentColor : nil))
                .help(behavior.alwaysSticky ? "Floats and stays visible on every workspace" : "Workspace where \(app.name) opens")
        }
    }

    private func wherePillBackground(tint: Color?) -> some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill((tint ?? Color.primary).opacity(tint != nil ? 0.14 : 0.065))
    }

    @ViewBuilder
    private func menuCheck(_ label: String, checked: Bool) -> some View {
        if checked {
            Label(label, systemImage: "checkmark")
        } else {
            Text(label)
        }
    }

    private var isInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.appId) != nil
    }

    private var layoutBinding: Binding<AppBehavior.Layout> {
        model.binding({ $0.behavior(of: app).layout }, { $0.setLayout($1, of: app, knownApps: model.knownApps) })
    }

    private func statusLine(behavior: AppBehavior, hasShortcut: Bool) -> String {
        if behavior.layout == .popup {
            return "Overlay · hides on click away"
        }
        if behavior.alwaysSticky {
            return "Pinned across all workspaces"
        }
        let count = model.windowCounts[app.appId] ?? 0
        var parts: [String] = []
        if count > 0 {
            parts.append("\(count) window\(count == 1 ? "" : "s")")
        } else if model.runningAppIds.contains(app.appId) {
            parts.append("Running")
        } else if !isInstalled {
            parts.append("Not installed")
        } else if hasShortcut {
            parts.append("Launches on shortcut")
        } else {
            parts.append("Not running")
        }
        if behavior.layout == .tile && behavior.otherWindowsTile {
            parts.append("extra windows tile")
        }
        return parts.joined(separator: " · ")
    }

    private func placementHelp(_ layout: AppBehavior.Layout) -> String {
        switch layout {
            case .tile: "Tile: arranged automatically inside its workspace's grid or accordion."
            case .float: "Float: free window you can move anywhere (or pin across all workspaces)."
            case .popup: "Pop-up: summons centered over your current workspace; hides when you press its key again or click away."
        }
    }
}

private struct PopupSizePopover: View {
    @ObservedObject var model: SettingsModel
    let scratchpadName: String
    let appName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(appName) Pop-up Size").font(.headline)
            Text("Summons centered over your current workspace without switching rooms. Press its shortcut again or click away to hide.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            PercentSlider(title: "Width", value: binding(\.widthPercent))
            PercentSlider(title: "Height", value: binding(\.heightPercent))
        }
        .padding(14)
        .frame(width: 280)
    }

    private func binding(_ keyPath: WritableKeyPath<Scratchpad, Int>) -> Binding<Double> {
        model.binding(
            { Double($0.scratchpads.first { $0.name == scratchpadName }?.scratchpad[keyPath: keyPath] ?? 70) },
            { doc, value in
                guard var pad = doc.scratchpads.first(where: { $0.name == scratchpadName })?.scratchpad else { return }
                pad[keyPath: keyPath] = Int(value)
                doc.setScratchpad(scratchpadName, pad)
            },
        )
    }
}

private struct EveryOtherAppBar: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "squares.leading.rectangle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 28)
            RowLabel(
                title: "Every other app",
                detail: "Default placement for apps not listed above",
            )
            Spacer()
            Picker("Every other app", selection: model.binding({ $0.everyOtherAppFloats }, { $0.setEveryOtherAppFloats($1) })) {
                Text("Tile").tag(false)
                Text("Float").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75))
    }
}

/// Picks an installed or running app (Running apps pinned first)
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
                        Text(app.name).lineLimit(1)
                        Spacer()
                        if model.runningAppIds.contains(app.appId) {
                            HStack(spacing: 4) {
                                Circle().fill(.green).frame(width: 5, height: 5)
                                Text("Running").font(.caption).foregroundStyle(.secondary)
                            }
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

struct PercentSlider: View {
    let title: String
    @Binding var value: Double

    var body: some View {
        LabeledContent(title) {
            HStack {
                Slider(value: $value, in: 20 ... 100, step: 5)
                Text("\(Int(value))%").monospacedDigit().foregroundStyle(.secondary).frame(width: 38, alignment: .trailing)
            }
        }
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
                Image(nsImage: model.icon(app.appId)).resizable().frame(width: 38, height: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Title Exceptions for \(app.name)").font(.title3.weight(.semibold))
                    Text("Override placement for windows whose title contains specific text.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(18)
            Divider().opacity(0.6)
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
            .padding(14)
        }
        .frame(width: 540, height: 520)
    }

    private func add() {
        let title = newTitle.trimmingCharacters(in: .whitespaces)
        if title.isEmpty { return }
        var rule = WindowRuleDraft()
        rule.appId = app.appId
        rule.windowTitleRegexSubstring = title
        rule.commands = ["layout floating"]
        var rules = model.doc.rules
        rules.insert(rule, at: model.doc.appRuleIndex(app) ?? rules.firstIndex(where: \.isEveryWindowRule) ?? rules.count)
        model.doc.rules = rules
        newTitle = ""
    }
}

private struct ExceptionEditor: View {
    @ObservedObject var model: SettingsModel
    let index: Int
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
                Picker("Placement", selection: commandChoice(["layout floating", "layout tiling"])) {
                    Text("Don't change").tag("")
                    Text("Tile").tag("layout tiling")
                    Text("Float").tag("layout floating")
                }
                Toggle("Pin across all workspaces", isOn: Binding(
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
                Text("This exception also matches other apps (“\(rule.wrappedValue.appNameRegexSubstring)”). Edit it in All Rules.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { title = rule.wrappedValue.windowTitleRegexSubstring }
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
            if !rows[rows.count - 1].isEmpty && x + size.width > width {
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
