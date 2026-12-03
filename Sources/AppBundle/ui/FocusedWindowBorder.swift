import AppKit
import Common

/// Transparent click-through window that draws a border around the focused window.
/// It's ordered right above the focused window, so windows that are in front of the focused window also cover the border
@MainActor
final class FocusedWindowBorder {
    static let shared = FocusedWindowBorder()

    private lazy var window: NSWindow = {
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.level = .normal
        window.collectionBehavior = [.transient, .ignoresCycle, .fullScreenNone]
        window.contentView = borderView
        return window
    }()
    private let borderView = BorderView()
    private var lastState: State? = nil

    // periphery:ignore - The properties are used by the synthesized Equatable conformance
    private struct State: Equatable {
        let frame: NSRect
        let color: RgbaColor
        let width: Int
        let radius: Int
        let aboveNativeWindowId: UInt32
    }

    private init() {}

    func hide() {
        if lastState == nil { return }
        lastState = nil
        window.orderOut(nil)
    }

    fileprivate func show(around rect: Rect, aboveNativeWindowId: UInt32, color: RgbaColor, _ cfg: FocusedBorderConfig) {
        let width = CGFloat(cfg.width)
        // AX coordinates have the origin in the top left corner of the main monitor. AppKit has it in the bottom left corner
        let frame = NSRect(
            x: rect.topLeftX - width,
            y: mainMonitorInfo.height - rect.maxY - width,
            width: rect.width + 2 * width,
            height: rect.height + 2 * width,
        )
        let state = State(frame: frame, color: color, width: cfg.width, radius: cfg.radius, aboveNativeWindowId: aboveNativeWindowId)
        if state == lastState { return }
        lastState = state
        borderView.color = color.nsColor
        borderView.lineWidth = width
        borderView.radius = CGFloat(cfg.radius)
        borderView.needsDisplay = true
        window.setFrame(frame, display: true)
        window.order(.above, relativeTo: Int(aboveNativeWindowId))
    }
}

private final class BorderView: NSView {
    var color: NSColor = .clear
    var lineWidth: CGFloat = 0
    var radius: CGFloat = 0

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
        let path = NSBezierPath(roundedRect: rect, xRadius: radius + lineWidth / 2, yRadius: radius + lineWidth / 2)
        path.lineWidth = lineWidth
        color.setStroke()
        path.stroke()
    }
}

/// Called at the end of every refresh session
@MainActor func updateFocusedWindowBorder() async throws {
    let cfg = config.focusedBorder
    let border = FocusedWindowBorder.shared
    guard cfg.isEnabled, TrayMenuModel.shared.isEnabled,
          NSEvent.pressedMouseButtons & 1 == 0, // Hide while windows are dragged
          let window = globalFocus.windowOrNil as? MacWindow,
          window.nodeWorkspace?.isVisible == true,
          // Only the window that's in use: not when another app, e.g. one AeroSpace doesn't manage, is in front, and not
          // for a hidden app
          !window.macApp.nsApp.isHidden,
          NSWorkspace.shared.frontmostApplication?.processIdentifier == window.macApp.pid,
          let nativeWindowId = window.macApp.nativeWindowId(of: window.windowId)
    else {
        border.hide()
        return
    }
    let rect: Rect? = switch window.windowParentCases {
        case .tilingContainer:
            switch window.lastAppliedLayoutPhysicalRect {
                // Too big for its slot, even with its minimum size. The border goes around the window
                case let slot? where window.learnedMinimumSize.width > slot.width + 2 || window.learnedMinimumSize.height > slot.height + 2:
                    try await window.getQuickRect(.cancellable) ?? slot
                case let slot?: slot
                case nil: try await window.getQuickRect(.cancellable)
            }
        case .floatingWindowsContainer:
            // Where the layout put it. The app would answer only once it's done moving the window, e.g. from the corner
            if window.macApp.hasPendingFrameChange(window.windowId), let rect = window.lastObservedFloatingRect {
                rect
            } else {
                try await window.getQuickRect(.cancellable)
            }
        case .macosFullscreenWindowsContainer, .macosHiddenAppsWindowsContainer, .macosMinimizedWindowsContainer,
             .macosPopupWindowsContainer, nil:
            nil
    }
    guard let rect else {
        border.hide()
        return
    }
    let color = window.isFloating ? cfg.floatingColor ?? cfg.color : cfg.color
    border.show(around: rect, aboveNativeWindowId: nativeWindowId, color: color, cfg)
}
