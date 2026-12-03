import ServiceManagement

@MainActor
func syncStartAtLogin() {
    guard !isDebug, !serverArgs.isReadOnly else { return }
    let service = SMAppService.mainApp
    let status = service.status
    do {
        if config.startAtLogin {
            // A newly installed app can have no background-task record yet (.notFound).
            if status != .enabled && status != .requiresApproval { try service.register() }
        } else if status == .enabled || status == .requiresApproval {
            try service.unregister()
        }
        SettingsModel.shared.loginItemProblem = if config.startAtLogin && service.status != .enabled {
            "Allow Aeroman in System Settings to start it at login."
        } else { nil }
    } catch {
        SettingsModel.shared.loginItemProblem = "macOS couldn't update the login item: \(error.localizedDescription)"
    }
}
