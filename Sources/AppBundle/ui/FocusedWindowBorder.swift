import AppKit
import Common

/// Transparent click-through window that draws a border around the focused window.
/// It's ordered right below the focused window, so child windows (extension popups, sheets, popovers) and any windows
/// in front of the focused window cover the border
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
    private var lastState: FocusedBorderState? = nil
    /// The focused window may have been raised since the border was ordered, leaving the border behind other windows.
    /// See: invalidateOrder
    private var orderInvalidated = false
    private var reorderJob: Task<Void, Never>? = nil

    private init() {}

    func hide() {
        orderInvalidated = false
        reorderJob?.cancel()
        if lastState == nil { return }
        lastState = nil
        window.orderOut(nil)
    }

    /// The next update orders the border below the window again, even if nothing else changed. E.g. macOS raises the
    /// windows of an activated app only after AeroSpace asked it to, and the border was already ordered below the old
    /// z-position by then
    func invalidateOrder() {
        if lastState != nil { orderInvalidated = true }
    }

    fileprivate func show(around rect: Rect, belowNativeWindowId: UInt32, color: RgbaColor, _ cfg: FocusedBorderConfig) {
        let width = CGFloat(cfg.width)
        // AX coordinates have the origin in the top left corner of the main monitor. AppKit has it in the bottom left corner
        let frame = NSRect(
            x: rect.topLeftX - width,
            y: mainMonitorInfo.height - rect.maxY - width,
            width: rect.width + 2 * width,
            height: rect.height + 2 * width,
        )
        let state = FocusedBorderState(frame: frame, color: color, width: cfg.width, radius: cfg.radius, belowNativeWindowId: belowNativeWindowId)
        let changes = FocusedBorderChanges(from: lastState, to: state, orderInvalidated: orderInvalidated)
        if changes.isEmpty { return }
        // Another window, or one that may be raised: not a window that is moved or resized
        let mayBeRaisedLater = lastState?.belowNativeWindowId != state.belowNativeWindowId || orderInvalidated
        lastState = state
        orderInvalidated = false // Any change orders the border
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if changes.contains(.style) {
            borderView.setStyle(color: color.nsColor.cgColor, width: width, radius: CGFloat(cfg.radius))
        }
        // The content view follows the size of the window, and its layer follows the size of the view
        if changes.contains(.frame) { window.setFrame(frame, display: false) }
        window.order(.below, relativeTo: Int(belowNativeWindowId))
        if mayBeRaisedLater { reorderLater(state) }
    }

    /// An app raises its window a moment after it's activated, e.g. when it's shown again after it was hidden, which leaves
    /// the border behind other windows. Nothing tells when it's done, so the border is ordered below the window again
    private func reorderLater(_ state: FocusedBorderState) {
        reorderJob?.cancel()
        reorderJob = Task.startUnstructured { @MainActor [weak self] in
            for delay in reorderDelays {
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled, self.lastState == state else { return }
                self.window.order(.below, relativeTo: Int(state.belowNativeWindowId))
            }
        }
    }
}

/// Between the orders after the border was ordered below another window. See: reorderLater
private let reorderDelays: [Duration] = [.milliseconds(80), .milliseconds(150), .milliseconds(300)]

struct FocusedBorderState: Equatable {
    let frame: NSRect
    let color: RgbaColor
    let width: Int
    let radius: Int
    let belowNativeWindowId: UInt32
}

/// What has to be done to show the border in the new state, after the old one
struct FocusedBorderChanges: OptionSet {
    let rawValue: Int

    static let frame = FocusedBorderChanges(rawValue: 1 << 0)
    static let style = FocusedBorderChanges(rawValue: 1 << 1)
    /// Order the border right below the window. Done on any change: the window could have been raised, leaving the
    /// border behind other windows
    static let order = FocusedBorderChanges(rawValue: 1 << 2)

    init(rawValue: Int) {
        self.rawValue = rawValue
    }

    /// `old`: nil if the border is hidden
    /// `orderInvalidated`: the focused window may have been raised since the border was ordered. See: FocusedWindowBorder.invalidateOrder
    init(from old: FocusedBorderState?, to new: FocusedBorderState, orderInvalidated: Bool = false) {
        guard let old else {
            self = [.frame, .style, .order]
            return
        }
        var changes: FocusedBorderChanges = []
        if old.frame != new.frame { changes.insert(.frame) }
        if old.color != new.color || old.width != new.width || old.radius != new.radius { changes.insert(.style) }
        if !changes.isEmpty || orderInvalidated || old.belowNativeWindowId != new.belowNativeWindowId { changes.insert(.order) }
        self = changes
    }
}

/// The border is drawn by the layer, on the GPU. Drawing it on the CPU took a bitmap of the size of the whole window, on
/// the main thread, on every change
private final class BorderView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {} // The layer has no content: only the border

    /// The same as stroking the rounded rect that is inset by half of `width` with `radius + width / 2`: the outer edge is
    /// the bounds with `radius + width`, and the inner edge is inset by `width` with `radius`. The layer draws its border
    /// inside the bounds
    func setStyle(color: CGColor, width: CGFloat, radius: CGFloat) {
        guard let layer else { return }
        layer.backgroundColor = nil
        layer.borderColor = color
        layer.borderWidth = width
        layer.cornerRadius = radius + width
        layer.cornerCurve = .circular
    }
}

/// Called at the end of every refresh session
@MainActor func updateFocusedWindowBorder() async throws {
    let cfg = config.focusedBorder
    let border = FocusedWindowBorder.shared
    let statusState = signposter.beginInterval("borderStatusCheck")
    let target = focusedBorderTarget(cfg)
    signposter.endInterval("borderStatusCheck", statusState)
    guard let (window, nativeWindowId) = target else {
        border.hide()
        return
    }
    let applyState = signposter.beginInterval("borderApply")
    defer { signposter.endInterval("borderApply", applyState) }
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
    border.show(around: rect, belowNativeWindowId: nativeWindowId, color: color, cfg)
}

/// Whether an AX notification from an app could mean its focused window was raised without activating another app
func shouldInvalidateFocusedBorderOrder(forAxNotification notif: String) -> Bool {
    notif == kAXFocusedWindowChangedNotification || notif == kAXMainWindowChangedNotification
}

/// The window to draw the border around. Nil if there's none
@MainActor private func focusedBorderTarget(_ cfg: FocusedBorderConfig) -> (MacWindow, UInt32)? {
    guard cfg.isEnabled, TrayMenuModel.shared.isEnabled,
          NSEvent.pressedMouseButtons & 1 == 0, // Hide while windows are dragged
          let window = globalFocus.windowOrNil as? MacWindow,
          window.nodeWorkspace?.isVisible == true,
          !window.isHiddenInCorner,
          // Only the window that's in use: not when another app, e.g. one AeroSpace doesn't manage, is in front, and not
          // for a hidden app
          focusedBorderAppState.isInUse(window.macApp.pid, at: .now),
          let nativeWindowId = window.macApp.nativeWindowId(of: window.windowId)
    else { return nil }
    return (window, nativeWindowId)
}
