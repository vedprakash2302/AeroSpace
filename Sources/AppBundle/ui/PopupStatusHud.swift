import AppKit
import Common
import SwiftUI

/// Whether the current refresh session was explicitly triggered by the user (shortcut, menu bar / Window Panel, or CLI)
/// rather than automatic window detection or startup
var isInteractiveUserAction: Bool {
    switch refreshSessionEvent {
        case .hotkeyBinding, .menuBarButton, .socketServer: true
        default: false
    }
}

/// Brief, non-activating floating HUD pill shown when a window or pop-up changes keep-open state
/// (e.g. pinned open, tiled, or returned to pop-up mode)
@MainActor
final class PopupStatusHud {
    static let shared = PopupStatusHud()

    private var panel: NSPanelHud? = nil
    private var dismissTask: Task<(), Never>? = nil
    private var showCount = 0

    private init() {}

    func show(symbol: String, title: String, subtitle: String? = nil, on monitor: MonitorInfo? = nil) {
        if isUnitTest || WindowPanel.shared.isShown { return }
        showCount += 1
        let generation = showCount
        dismissTask?.cancel()

        let panel = self.panel ?? makePanel()
        self.panel = panel

        let hostingView = NSHostingView(rootView: PopupStatusHudView(symbol: symbol, title: title, subtitle: subtitle))
        hostingView.sizingOptions = [.intrinsicContentSize]
        panel.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        let size = hostingView.fittingSize

        let screen = targetScreen(for: monitor)
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let origin = NSPoint(
            x: (visible.midX - size.width / 2).rounded(),
            y: (visible.maxY - size.height - 28).rounded(),
        )
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.invalidateShadow()

        if !panel.isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            panel.animator().alphaValue = 1
        }

        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self, self.showCount == generation, let panel = self.panel else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                panel.animator().alphaValue = 0
            } completionHandler: {
                MainActor.assumeIsolated {
                    guard self.showCount == generation else { return }
                    panel.orderOut(nil)
                    panel.contentView = nil
                }
            }
        }
    }

    private func makePanel() -> NSPanelHud {
        let panel = NSPanelHud()
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        return panel
    }

    private func targetScreen(for monitor: MonitorInfo?) -> NSScreen? {
        guard let monitor else { return NSScreen.main ?? NSScreen.screens.first }
        let mainHeight = mainMonitorInfo.height
        let center = CGPoint(
            x: monitor.rect.topLeftX + monitor.rect.width / 2,
            y: mainHeight - (monitor.rect.topLeftY + monitor.rect.height / 2),
        )
        return NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.main ?? NSScreen.screens.first
    }
}

private struct PopupStatusHudView: View {
    let symbol: String
    let title: String
    let subtitle: String?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .fixedSize()
        .glassEffect(.regular, in: Capsule())
    }
}
