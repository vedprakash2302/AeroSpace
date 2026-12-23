import AppKit
import Common

/// A layout request is not proof of visibility. Only WindowServer can transition a window back to visible.
enum BorderVisibility: Equatable {
    case unverified, visible, minimized, destroyed

    init?(notification: String) {
        switch notification {
            case kAXUIElementDestroyedNotification: self = .destroyed
            case kAXWindowMiniaturizedNotification: self = .minimized
            case kAXWindowDeminiaturizedNotification: self = .unverified
            default: return nil
        }
    }

    mutating func invalidate() {
        if self == .visible { self = .unverified }
    }

    var canVerify: Bool { self == .visible || self == .unverified }
}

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
        window.animationBehavior = .none
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.level = .normal
        window.collectionBehavior = [.transient, .ignoresCycle, .fullScreenNone]
        window.contentView = borderView
        return window
    }()
    private let borderView = BorderView()
    private var lastState: FocusedBorderState? = nil
    private weak var target: MacWindow?
    private var confirmed: (layout: Rect?, rect: Rect)?
    /// The focused window may have been raised since the border was ordered, leaving the border behind other windows.
    /// See: invalidateOrder
    private var orderInvalidated = false
    private var reorderJob: Task<Void, Never>? = nil

    private init() {}

    func hide() {
        target = nil
        orderInvalidated = false
        reorderJob?.cancel()
        reorderJob = nil
        withdraw()
    }

    func hide(ifTarget window: Window) {
        if target === window { hide() }
    }

    func hideUnlessOwned(by pid: pid_t) {
        if let target, target.app.pid != pid { hide() }
    }

    private func withdraw() {
        confirmed = nil
        if lastState == nil { return }
        lastState = nil
        window.orderOut(nil)
    }

    /// The next update orders the border below the window again, even if nothing else changed. E.g. macOS raises the
    /// windows of an activated app only after AeroSpace asked it to, and the border was already ordered below the old
    /// z-position by then
    func invalidateOrder() {
        if target != nil { orderInvalidated = true }
    }

    func restored(_ window: MacWindow, rect: Rect) {
        guard target === window, let (current, id) = focusedBorderTarget(config.focusedBorder), current === window else { return }
        confirmed = (window.borderLayoutRect, rect)
        show(around: rect, belowNativeWindowId: id, floating: window.isFloating)
        orderInvalidated = false
        verify(window, nativeId: id, immediately: false)
    }

    /// An AX move may arrive after even the last restore check. Moves matching our own frame don't trigger a refresh.
    func movedWhileWaiting(_ window: MacWindow) {
        guard target === window, window.cornerRestore == nil, reorderJob == nil,
              let (current, id) = focusedBorderTarget(config.focusedBorder), current === window else { return }
        verify(window, nativeId: id, immediately: true)
    }

    fileprivate func update(_ window: MacWindow, nativeId: CGWindowID) {
        let changed = target !== window
        if changed {
            reorderJob?.cancel()
            reorderJob = nil
            target = window
            confirmed = nil
        }
        // A returning workspace has one check for all its windows. Don't order against a predicted slot in the meantime.
        if let restore = window.cornerRestore {
            // A cancelled layout may have queued the frame and never reached the batch at the end of the session.
            if !restore.started { CornerRestore.verify([window]) }
            withdraw()
            return
        }
        let layout = window.borderLayoutRect
        if confirmed?.layout != layout { confirmed = nil }
        let rect = confirmed?.rect ?? window.fastBorderRect
        let needsSample = window.borderVisibility != .visible || rect == nil
        let previous = lastState
        if !needsSample, let rect {
            // No IPC to obtain geometry when switching visible tiles or resizing. Recheck an invalidated order before
            // using it again: e.g. AXMainWindowChanged may arrive before AXUIElementDestroyed.
            if changed || !orderInvalidated { show(around: rect, belowNativeWindowId: nativeId, floating: window.isFloating) }
        } else if changed || window.borderVisibility != .visible {
            withdraw()
        }
        if changed || orderInvalidated || (reorderJob == nil && needsSample) {
            verify(window, nativeId: nativeId, immediately: needsSample || orderInvalidated)
        } else if reorderJob == nil, previous?.frame != lastState?.frame {
            // A resize alone doesn't raise the window. Check for e.g. a clamped size once, without reordering it.
            verify(window, nativeId: nativeId, immediately: false, resizeOnly: true)
        }
        orderInvalidated = false
    }

    private func show(around rect: Rect, belowNativeWindowId: UInt32, floating: Bool, reorder: Bool = false) {
        let cfg = config.focusedBorder
        let color = floating ? cfg.floatingColor ?? cfg.color : cfg.color
        let width = CGFloat(cfg.width)
        // AX coordinates have the origin in the top left corner of the main monitor. AppKit has it in the bottom left corner
        let frame = NSRect(
            x: rect.topLeftX - width,
            y: mainMonitorInfo.height - rect.maxY - width,
            width: rect.width + 2 * width,
            height: rect.height + 2 * width,
        )
        let state = FocusedBorderState(frame: frame, color: color, width: cfg.width, radius: cfg.radius, belowNativeWindowId: belowNativeWindowId)
        let changes = FocusedBorderChanges(from: lastState, to: state, orderInvalidated: reorder)
        if changes.isEmpty { return }
        lastState = state
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if changes.contains(.style) {
            borderView.setStyle(color: color.nsColor.cgColor, width: width, radius: CGFloat(cfg.radius))
        }
        // The content view follows the size of the window, and its layer follows the size of the view
        if changes.contains(.frame) { window.setFrame(frame, display: false) }
        window.order(.below, relativeTo: Int(belowNativeWindowId))
    }

    /// Some apps raise themselves well after activation. Keep the retries tied to the target, not to a particular
    /// frame or style. A hide or target change cancels the job, including a WindowServer reply already in flight.
    private func verify(_ window: MacWindow, nativeId: CGWindowID, immediately: Bool, resizeOnly: Bool = false) {
        reorderJob?.cancel()
        let start = ContinuousClock.now
        reorderJob = Task.startUnstructured { @MainActor in
            defer { if !Task.isCancelled { self.reorderJob = nil } }
            let times: [Duration] = resizeOnly ? [.milliseconds(100)] : verificationTimes
            for delay in times where immediately || delay != .zero {
                if delay != .zero { try? await Task.sleep(until: start + delay, clock: .continuous) }
                if Task.isCancelled { return }
                let frame = self.lastState?.frame
                let layout = window.borderLayoutRect
                let snapshot = await fetchWindowSnapshots([nativeId])[nativeId]
                guard !Task.isCancelled, self.target === window else { return }
                guard let (current, id) = focusedBorderTarget(config.focusedBorder), current === window, id == nativeId else {
                    self.hide()
                    return
                }
                if self.lastState?.frame != frame || window.borderLayoutRect != layout { continue } // A more recent resize won the race
                guard let snapshot, snapshot.placement(for: window.app.pid, on: globalUnsortedMonitorInfos.map(\.visibleRect)) == .visible else {
                    window.borderVisibility.invalidate()
                    self.withdraw()
                    continue
                }
                self.confirmed = (layout, snapshot.rect)
                window.borderVisibility = .visible
                self.show(around: snapshot.rect, belowNativeWindowId: nativeId, floating: window.isFloating, reorder: !resizeOnly)
            }
        }
    }
}

private extension MacWindow {
    var borderLayoutRect: Rect? { isFloating ? lastObservedFloatingRect : lastAppliedLayoutPhysicalRect }

    /// Use a confirmed frame or a reliable layout prediction. A clamped tile, fullscreen layout or floating window
    /// moved by the user needs a sample, not a blocking AX read.
    @MainActor var fastBorderRect: Rect? {
        let known = isFloating ? (macApp.hasPendingFrameChange(windowId) ? lastObservedFloatingRect : nil) : macApp.settledRect(windowId)
        if let known {
            guard known.width > 1, known.height > 1, globalUnsortedMonitorInfos.contains(where: { known.isVisible(on: $0.visibleRect) }) else { return nil }
            return known
        }
        if isFloating { return nil }
        guard let slot = lastAppliedLayoutPhysicalRect, slot.width > 1, slot.height > 1,
              learnedMinimumSize.width <= slot.width + 2, learnedMinimumSize.height <= slot.height + 2 else { return nil }
        return slot
    }
}

private let verificationTimes: [Duration] = [.zero, .milliseconds(80), .milliseconds(230), .milliseconds(530)]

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
@MainActor func updateFocusedWindowBorder() {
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
    border.update(window, nativeId: nativeWindowId)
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
          window.lifeStatus == .alive, window.borderVisibility.canVerify,
          MacWindow.allWindowsMap[window.windowId] === window,
          MacApp.allAppsMap[window.app.pid] === window.macApp,
          window.nodeWorkspace?.isVisible == true,
          !window.isHiddenInCorner,
          // Only the window that's in use: not when another app, e.g. one AeroSpace doesn't manage, is in front, and not
          // for a hidden app
          focusedBorderAppState.isInUse(window.macApp.pid, at: .now),
          let nativeWindowId = window.macApp.nativeWindowId(of: window.windowId), nativeWindowId != kCGNullWindowID
    else { return nil }
    switch window.windowParentCases {
        case .tilingContainer, .floatingWindowsContainer: return (window, nativeWindowId)
        default: return nil
    }
}
