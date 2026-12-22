import Common
import Foundation
import SwiftUI

@MainActor
public func menuBar(viewModel: TrayMenuModel) -> some Scene { // todo should it be converted to "SwiftUI struct"?
    MenuBarExtra {
        let shortIdentification = "\(aeroSpaceAppName) v\(aeroSpaceAppVersion) \(gitShortHash)"
        let identification      = "\(aeroSpaceAppName) v\(aeroSpaceAppVersion) \(gitHash)"

        if viewModel.axPermissionStatus == .granted {
            UpdateMenuItem()
            if let token: RunSessionGuard = .isServerEnabled, viewModel.lastReloadConfigContainedWarnings {
                Button {
                    Task.startUnstructured {
                        try await runLightSession(.menuBarButton, token) {
                            let args: ReloadConfigCmdArgs = ReloadConfigCmdArgs(rawArgs: []).with(\.warningsAsErrors, true)
                            _ = await reloadConfig_nonCancellable(args: args)
                        }
                    }
                } label: {
                    Label("Config contains warnings…", systemImage: "exclamationmark.triangle.fill")
                }
                Divider()
            }
            if let token: RunSessionGuard = .isServerEnabled, !viewModel.keptLiveWindows.isEmpty {
                Text("Live / Sharing")
                ForEach(viewModel.keptLiveWindows) { item in
                    let isAutoOnly = item.isAutoDetected && !item.isManual
                    let source = isAutoOnly ? "Auto" : "Manual"
                    let ws = item.workspaceName.map { " · ws \($0)" } ?? ""
                    let title = isAutoOnly
                        ? "Ignore Sharing on \(item.appName) (\(source)\(ws))"
                        : "Stop Keeping \(item.appName) Live (\(source)\(ws))"
                    Button {
                        Task.startUnstructured {
                            try await runLightSession(.menuBarButton, token) {
                                stopKeepingWindowLive(windowId: item.windowId)
                            }
                        }
                    } label: {
                        Label(title, systemImage: "record.circle")
                    }
                }
                Divider()
            }
            if let token: RunSessionGuard = .isServerEnabled, !viewModel.keptOpenPopups.isEmpty {
                Text("Tiled Pop-ups")
                ForEach(viewModel.keptOpenPopups) { item in
                    let detail = item.workspaceName.map { "ws \($0)" } ?? "Tiled"
                    Button {
                        Task.startUnstructured {
                            try await runLightSession(.menuBarButton, token) {
                                returnKeptOpenPopupToPopupMode(pid: item.pid)
                            }
                        }
                    } label: {
                        Label(
                            "Return \(item.appName) to Pop-up (\(detail))",
                            systemImage: "rectangle.center.inset.filled",
                        )
                    }
                }
                Divider()
            }
            if let token: RunSessionGuard = .isServerEnabled {
                Text("Workspaces")
                ForEach(viewModel.workspaces, id: \.name) { workspace in
                    Button {
                        Task.startUnstructured {
                            try await runLightSession(.menuBarButton, token) { _ = Workspace.get(byName: workspace.name).focusWorkspace() }
                        }
                    } label: {
                        Toggle(isOn: .constant(workspace.isFocused)) {
                            Text(workspace.name + workspace.suffix).font(.system(.body, design: .monospaced))
                        }
                    }
                }
                Divider()
            }
            Button("Settings…") {
                let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
                SettingsWindowController.shared.show(on: screen)
            }.keyboardShortcut(",", modifiers: .command)
            if let token: RunSessionGuard = .isServerEnabled {
                Button("Window Panel") {
                    Task.startUnstructured {
                        try await runLightSession(.menuBarButton, token) {
                            if let window = globalFocus.windowOrNil {
                                await WindowPanel.shared.toggle(for: window)
                            }
                        }
                    }
                }
            }
            Button(viewModel.isEnabled ? "Pause Aeroman" : "Resume Aeroman") {
                Task.startUnstructured {
                    try await runLightSession(.menuBarButton, .forceRun) {
                        _ = await EnableCommand(args: EnableCmdArgs(rawArgs: [], targetState: .toggle))
                            .run(.defaultEnv, .emptyStdin)
                    }
                }
            }.keyboardShortcut("E", modifiers: .command)
            reloadConfigButton(warningsAsErrors: false)
            Divider()
            Menu("More") {
                getExperimentalUISettingsMenu(viewModel: viewModel)
                openConfigButton()
                Divider()
                Text(shortIdentification)
                checkForUpdatesButton()
                Button("Copy Version Info") { identification.copyToClipboard() }
                    .keyboardShortcut("C", modifiers: .command)
                Divider()
                Button {
                    NSWorkspace.shared.open(URL(string: "https://github.com/sponsors/nikitabobko").orDie())
                    viewModel.sponsorshipMessage = sponsorshipPrompts.randomElement().orDie()
                } label: {
                    Text("Sponsor AeroSpace on GitHub")
                    Text(viewModel.sponsorshipMessage)
                }
            }
        } else {
            Button("Aeroman requires accessibility permission to move windows") {
                viewModel.axPermissionStatus = .waitingWithPrompt
            }
            Divider()
            Text(shortIdentification)
            Button("Copy Version Info") { identification.copyToClipboard() }
                .keyboardShortcut("C", modifiers: .command)
        }
        Button("Quit \(aeroSpaceAppName)") {
            Task.startUnstructured {
                terminationHandler?.beforeTermination()
                terminateApp()
            }
        }.keyboardShortcut("Q", modifiers: .command)
    } label: {
        switch (viewModel.axPermissionStatus, viewModel.isEnabled) {
            case (.granted, true):
                MenuBarLabel().environmentObject(viewModel)
            case (.granted, false):
                Image(systemName: "pause.circle.fill")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            case (_, _):
                Image(systemName: "exclamationmark.triangle.fill")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
        }
    }
}

@MainActor @ViewBuilder
func openConfigButton(showShortcutGroup: Bool = false) -> some View {
    let editor = textEditorToOpenConfig()
    let button = Button("Open config in '\(editor.lastPathComponent)'") {
        let fallbackConfig: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: configDotfileName)
        switch findCustomConfigUrl() {
            case .file(let url):
                url.open(with: editor)
            case .noCustomConfigExists:
                _ = try? FileManager.default.copyItem(atPath: defaultConfigUrl.path, toPath: fallbackConfig.path)
                fallbackConfig.open(with: editor)
            case .ambiguousConfigError:
                fallbackConfig.open(with: editor)
        }
    }.keyboardShortcut(",", modifiers: [.command, .shift])
    switch showShortcutGroup {
        case true: shortcutGroup(label: Text("⇧ ⌘ ,"), content: button)
        case false: button
    }
}

@MainActor @ViewBuilder
func reloadConfigButton(showShortcutGroup: Bool = false, warningsAsErrors: Bool) -> some View {
    if let token: RunSessionGuard = .isServerEnabled {
        let button = Button("Reload config") {
            Task.startUnstructured {
                try await runLightSession(.menuBarButton, token) {
                    let args: ReloadConfigCmdArgs = ReloadConfigCmdArgs(rawArgs: []).with(\.warningsAsErrors, warningsAsErrors)
                    _ = await reloadConfig_nonCancellable(args: args)
                }
            }
        }.keyboardShortcut("R", modifiers: .command)
        switch showShortcutGroup {
            case true: shortcutGroup(label: Text("⌘ R"), content: button)
            case false: button
        }
    }
}

func shortcutGroup(label: some View, content: some View) -> some View {
    GroupBox {
        VStack(alignment: .trailing, spacing: 6) {
            label
                .foregroundStyle(Color.secondary)
            content
        }
    }
}

/// The menu is built again on every workspace switch, and looking for the config and asking Launch Services takes a
/// while. So the editor is looked for once, and again after the config is reloaded. See:
/// invalidateTextEditorToOpenConfigCache
@MainActor private var cachedTextEditorToOpenConfig: URL? = nil

@MainActor private func textEditorToOpenConfig() -> URL {
    cachedTextEditorToOpenConfig ?? getTextEditorToOpenConfig().also { cachedTextEditorToOpenConfig = $0 }
}

@MainActor func invalidateTextEditorToOpenConfigCache() {
    cachedTextEditorToOpenConfig = nil
}

private func getTextEditorToOpenConfig() -> URL {
    NSWorkspace.shared.urlForApplication(toOpen: findCustomConfigUrl().urlOrNil ?? defaultConfigUrl)?
        .takeIf { $0.lastPathComponent != "Xcode.app" } // Blacklist Xcode. It is too heavy to open plain text files
        ?? URL(filePath: "/System/Applications/TextEdit.app")
}
