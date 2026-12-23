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
/// It's ordered immediately below the focused window, or immediately above it if the stroke has to extend inside.
/// Child windows (extension popups, sheets, popovers) and windows further in front still cover it.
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
    private var targetRect: Rect?
    private weak var target: MacWindow?
    private weak var draggedTarget: MacWindow?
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
        if draggedTarget === window { draggedTarget = nil }
        if target === window { hide() }
    }

    /// The pointer starts moving well before many apps send AXMoved. Use the displayed frame, not an AX query, for
    /// title bars and resize handles. The AX notification also covers apps with custom drag regions.
    func dragBegan(at point: CGPoint) {
        guard let target, let targetRect, isBorderDragStart(point, frame: targetRect) else { return }
        dragged(target)
    }

    func dragged(_ window: Window) {
        guard let target, target === window else { return }
        draggedTarget = target
        target.borderVisibility.invalidate()
        hide()
    }

    func isBeingDragged(_ window: Window) -> Bool {
        (draggedTarget === window || currentlyManipulatedWithMouseWindowId == window.windowId) && isLeftMouseButtonDown
    }

    /// Start the geometry read at mouse-up, in parallel with the drag-end layout. Never reuse the pre-drag slot.
    func dragEnded() {
        defer { draggedTarget = nil }
        // A refresh may already have hidden the border while the button was down, before the first drag event.
        guard target == nil, draggedTarget != nil || currentlyManipulatedWithMouseWindowId != nil,
              let (current, id) = focusedBorderTarget(config.focusedBorder),
              current === draggedTarget || current.windowId == currentlyManipulatedWithMouseWindowId
        else { return }
        current.borderVisibility.invalidate()
        // The drag-end pre-layout snaps a tile into its slot. Don't flash its free-drag frame first.
        if !current.isFloating, current.windowId == currentlyManipulatedWithMouseWindowId { return }
        update(current, nativeId: id)
    }

    func hideUnlessOwned(by pid: pid_t) {
        if let target, target.app.pid != pid { hide() }
    }

    private func withdraw() {
        confirmed = nil
        targetRect = nil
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
        // Activation, unhide and AX focus events often land together. Don't cancel an in-flight first sample for
        // the same window: its first successful presentation always orders the border anyway.
        if changed || (orderInvalidated && lastState != nil) || (reorderJob == nil && (needsSample || orderInvalidated)) {
            verify(window, nativeId: nativeId, immediately: needsSample || orderInvalidated)
        } else if reorderJob == nil, previous?.frame != lastState?.frame {
            // A resize alone doesn't raise the window. Check for e.g. a clamped size once, without reordering it.
            verify(window, nativeId: nativeId, immediately: false, resizeOnly: true)
        }
        orderInvalidated = false
    }

    private func show(around rect: Rect, belowNativeWindowId: UInt32, floating: Bool, reorder: Bool = false) {
        guard let target else { return }
        let cfg = config.focusedBorder
        let color = floating ? cfg.floatingColor ?? cfg.color : cfg.color
        let width = CGFloat(cfg.width)
        targetRect = rect
        let geometry = target.borderGeometry(around: rect, width: width)
        let bounds = geometry.bounds
        // AX coordinates have the origin in the top left corner of the main monitor. AppKit has it in the bottom left corner
        let frame = NSRect(
            x: bounds.minX,
            y: mainMonitorInfo.height - bounds.maxY,
            width: bounds.width,
            height: bounds.height,
        )
        let state = FocusedBorderState(frame: frame, color: color, width: cfg.width, radius: cfg.radius,
                                       belowNativeWindowId: belowNativeWindowId, drawAbove: geometry.drawAbove)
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
        window.order(geometry.drawAbove ? .above : .below, relativeTo: Int(belowNativeWindowId))
    }

    /// Some apps raise themselves well after activation. Keep the retries tied to the target, not to a particular
    /// frame or style. A hide or target change cancels the job, including a WindowServer reply already in flight.
    private func verify(_ window: MacWindow, nativeId: CGWindowID, immediately: Bool, resizeOnly: Bool = false) {
        reorderJob?.cancel()
        let afterDrag = draggedTarget === window
        let start = ContinuousClock.now
        reorderJob = Task.startUnstructured { @MainActor in
            defer { if !Task.isCancelled { self.reorderJob = nil } }
            let times = resizeOnly ? [Duration.milliseconds(100)] : borderCheckTimes(immediately: immediately, floating: window.isFloating)
            var result = BorderCheck.complete
            for delay in times {
                // Don't replay missed deadlines if a WindowServer read took longer than a frame.
                if !shouldCheckBorder(at: delay, elapsed: start.duration(to: .now), hasBorder: self.lastState != nil) { continue }
                if delay != .zero { try? await Task.sleep(until: start + delay, clock: .continuous) }
                if Task.isCancelled { return }
                result = await self.check(window, nativeId: nativeId, reorder: !resizeOnly, afterDrag: afterDrag)
            }
            // Only a conflict at the last deadline needs follow-up. Sleep off the session path, and only
            // while the same target owns the job. Ordinary focus changes and resizes do no extra work.
            var desktopRetries = [120, 250, 500, 1000, 2000, 4000, 8000].makeIterator()
            var frameRetries = 2
            while !Task.isCancelled {
                switch result {
                    case .complete: return
                    case .overview:
                        guard let ms = desktopRetries.next() else { return }
                        try? await Task.sleep(for: .milliseconds(ms))
                    case .settling:
                        guard frameRetries > 0 else { return }
                        frameRetries -= 1
                        await MacApp.waitForFrames(of: [window], timeout: .seconds(1))
                        try? await Task.sleep(for: .milliseconds(100))
                }
                if Task.isCancelled { return }
                result = await self.check(window, nativeId: nativeId, reorder: !resizeOnly)
            }
        }
    }

    private enum BorderCheck { case complete, settling, overview }

    private func check(_ window: MacWindow, nativeId: CGWindowID, reorder: Bool, afterDrag: Bool = false) async -> BorderCheck {
        let layout = window.borderLayoutRect
        let frame = lastState?.frame
        let sampledAt = ContinuousClock.now
        // The pre-drag layout is known to be stale. Go straight to the scaled-window-safe read on drop.
        let snapshots = await fetchWindowSnapshots([nativeId], expected: targetRect ?? (afterDrag ? nil : layout))
        guard !Task.isCancelled, target === window else { return .complete }
        guard let (current, id) = focusedBorderTarget(config.focusedBorder), current === window, id == nativeId else {
            hide()
            return .complete
        }
        guard let snapshots else { return .overview }
        guard lastState?.frame == frame else { return .settling }
        guard let snapshot = snapshots[nativeId], snapshot.placement(for: window.app.pid, on: globalUnsortedMonitorInfos.map(\.visibleRect)) == .visible else {
            window.borderVisibility.invalidate()
            withdraw()
            return .complete
        }
        // The layout running alongside a drop can have learned this exact frame while the read was in flight.
        let latest = window.borderLayoutRect
        guard (latest == layout || latest == snapshot.rect),
              window.macApp.canConfirmBorder(window.windowId, rect: snapshot.rect, sampledAt: sampledAt) else { return .settling }
        confirmed = (latest, snapshot.rect)
        window.borderVisibility = .visible
        show(around: snapshot.rect, belowNativeWindowId: nativeId, floating: window.isFloating, reorder: reorder)
        return .complete
    }
}

private extension MacWindow {
    /// Use a confirmed frame or a reliable layout prediction. A clamped tile or floating window
    /// moved by the user needs a sample, not a blocking AX read.
    @MainActor var fastBorderRect: Rect? {
        let known = isFloating ? (macApp.hasPendingFrameChange(windowId) ? lastObservedFloatingRect : nil) : macApp.settledRect(windowId)
        if let known {
            guard known.width > 1, known.height > 1, globalUnsortedMonitorInfos.contains(where: { known.isVisible(on: $0.visibleRect) }) else { return nil }
            return known
        }
        if isFloating { return nil }
        guard let slot = borderLayoutRect, slot.width > 1, slot.height > 1,
              learnedMinimumSize.width <= slot.width + 2, learnedMinimumSize.height <= slot.height + 2 else { return nil }
        return slot
    }
}

/// Mac apps often combine a toolbar and title bar. Leave content selection and dragging files alone.
func isBorderDragStart(_ point: CGPoint, frame: Rect) -> Bool {
    let edge: CGFloat = 12
    guard point.x >= frame.minX - edge, point.x <= frame.maxX + edge,
          point.y >= frame.minY - edge, point.y <= frame.maxY + edge else { return false }
    return point.y <= frame.minY + 64 || point.y >= frame.maxY - edge ||
        point.x <= frame.minX + edge || point.x >= frame.maxX - edge
}

private let firstReorderMs = 80
private let reorderTimes: [Duration] = [.milliseconds(firstReorderMs), .milliseconds(230), .milliseconds(530)]
private let floatingAppearanceTimes = stride(from: 0, to: firstReorderMs, by: 8).map { Duration.milliseconds($0) } + reorderTimes

/// A hidden pop-up may not yet be ordered in when macOS announces activation. Check at roughly frame intervals
/// until it appears, then only at the usual delayed raises. All deadlines are relative to the original request.
func borderCheckTimes(immediately: Bool, floating: Bool) -> [Duration] {
    guard immediately else { return reorderTimes }
    return floating ? floatingAppearanceTimes : [.zero] + reorderTimes
}

func shouldCheckBorder(at delay: Duration, elapsed: Duration, hasBorder: Bool) -> Bool {
    delay == .zero || delay >= .milliseconds(firstReorderMs) || (!hasBorder && elapsed < delay)
}

struct FocusedBorderState: Equatable {
    let frame: NSRect
    let color: RgbaColor
    let width: Int
    let radius: Int
    let belowNativeWindowId: UInt32
    var drawAbove = false
}

/// What has to be done to show the border in the new state, after the old one
struct FocusedBorderChanges: OptionSet {
    let rawValue: Int

    static let frame = FocusedBorderChanges(rawValue: 1 << 0)
    static let style = FocusedBorderChanges(rawValue: 1 << 1)
    /// Keep the border immediately adjacent in the stacking order, even if the window has since been raised.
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
        if !changes.isEmpty || orderInvalidated || old.belowNativeWindowId != new.belowNativeWindowId || old.drawAbove != new.drawAbove { changes.insert(.order) }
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
          let window = globalFocus.windowOrNil as? MacWindow,
          !FocusedWindowBorder.shared.isBeingDragged(window),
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
