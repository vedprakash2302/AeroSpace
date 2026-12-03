import ServiceManagement

@MainActor
func syncStartAtLogin() {
    guard !isDebug, !serverArgs.isReadOnly else { return }
    let service = SMAppService.mainApp
    if config.startAtLogin {
        if service.status == .notRegistered { try? service.register() }
    } else if service.status == .enabled || service.status == .requiresApproval {
        try? service.unregister()
    }
}
