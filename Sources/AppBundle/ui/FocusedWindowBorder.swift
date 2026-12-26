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
        window.alphaValue = 0
        window.contentView = borderView
        return window
    }()
    private let borderView = BorderView()
    private var lastState: FocusedBorderState? = nil
    /// Whether `window` is currently ordered in WindowServer (possibly invisible at alpha 0 during a drag or brief transition).
    private var isWindowOrdered = false
    private var idleOrderOutJob: Task<Void, Never>? = nil
    private var targetRect: Rect?
    private weak var target: MacWindow?
    private weak var draggedTarget: MacWindow?
    private var draggedTargetGeneration: UInt64? = nil
    /// The size that the dragged window had when the border was hidden. If it changes, the window is resized, not moved
    private var draggedTargetSize: CGSize? = nil
    private var liveResize: LiveResize? = nil
    private var liveResizeEndJob: Task<Void, Never>? = nil
    private var resizeSlackJob: Task<Void, Never>? = nil
    private var activeDrag: ActiveDrag? = nil
    /// Last release generation handled by `dragEnded`, deduplicating tap + AppKit global monitor deliveries.
    private var lastEndedUpGeneration: UInt64? = nil
    /// Bounded window after a tiled drag ends before AX/layout snaps the tile back into its slot.
    private var pendingTiledSnap: PendingTiledSnap? = nil
    /// True when a floating three-finger drag stopped moving and the border was restored before macOS's ~660 ms delayed mouse-up.
    private var settledDuringDrag = false
    private var lastDragActivityAt: ContinuousClock.Instant = .now
    private var dragSettleJob: Task<Void, Never>? = nil
    private var confirmed: (layout: Rect?, rect: Rect)?
    /// Single source of truth for zero-IPC popup gesture sizing on mouse-down; invalidated on resize/hide.
    private var confirmedSizeCache: (windowId: OpaqueWindowId, size: CGSize)? = nil
    /// The focused window may have been raised since the border was ordered, leaving the border behind other windows.
    /// See: invalidateOrder
    private var orderInvalidated = false
    private var reorderJob: Task<Void, Never>? = nil
    private var windowGoneJob: Task<Void, Never>? = nil
    /// The last window that went away with the border on it. An app doesn't always tell that it shows its window again
    private var goneWindowId: CGWindowID? = nil
    private let moveWakeSignal = AwaitableSignal()
    private var moveWakeGeneration: UInt64 = 0

    private struct ActiveDrag {
        let generation: UInt64
        let startPoint: CGPoint
        let gestureWindowDrag: Bool
        let isLikelyThreeFingerDrag: Bool
        /// Target already evaluated against a live `targetRect` when `dragBegan` ran; never re-evaluated during text selection.
        let evaluatedTargetWindowId: OpaqueWindowId?
    }

    /// While the user drags a window's edge, the border stays and follows the window, so that nothing has to come back
    /// after the release: macOS tells about the release of a three-finger drag ~660 ms late, and some apps, e.g. WhatsApp,
    /// are still resizing by then. It ends once the window settles after the release
    private struct LiveResize {
        weak var window: MacWindow?
        let nativeId: CGWindowID
        let generation: UInt64
        let startRect: Rect
        /// The edge was grabbed, but the window is yet to change. It can still turn out to be a move
        var hasResized: Bool
        var changedAt: ContinuousClock.Instant
        var lastRect: Rect
        var isReleased = false
    }

    private struct PendingTiledSnap {
        let windowId: OpaqueWindowId
        let startedAt: ContinuousClock.Instant
        let suppressUntil: ContinuousClock.Instant
        let confirmUntil: ContinuousClock.Instant
    }

    private init() {}

    func hide() {
        target = nil
        endLiveResize()
        orderInvalidated = false
        reorderJob?.cancel()
        reorderJob = nil
        dragSettleJob?.cancel()
        dragSettleJob = nil
        settledDuringDrag = false
        confirmedSizeCache = nil
        clearNotifyMainOnNextDrag()
        withdraw(keepOrdered: false)
    }

    /// Clear drag-suppression state when AeroSpace is disabled mid-drag.
    func resetDragState() {
        endLiveResize()
        draggedTarget = nil
        draggedTargetGeneration = nil
        activeDrag = nil
        pendingTiledSnap = nil
        settledDuringDrag = false
        dragSettleJob?.cancel()
        dragSettleJob = nil
        clearNotifyMainOnNextDrag()
    }

    /// Hide while a drag is actively suppressing the border. Keeps the window ordered at alpha 0 so macOS 26 does not
    /// pay the 7–60 ms `orderOut` + `UIIntelligenceSupport`/`CoreSpotlight` XPC churn and 34 ms WindowServer re-realization.
    fileprivate func hideForDrag() {
        target = nil
        orderInvalidated = false
        reorderJob?.cancel()
        reorderJob = nil
        withdraw(keepOrdered: true)
    }

    /// Called when an eligible focused window is already being manipulated (e.g. an unfocused floating window whose
    /// `AXMoved` arrived before it became `target`), ensuring drag ownership and 3-finger settle are established.
    fileprivate func suppressForDrag(_ window: MacWindow) {
        if startLiveResizeIfPossible(window) { return }
        if draggedTarget !== window {
            draggedTarget = window
            draggedTargetSize = liveRect(of: window)?.size
            draggedTargetGeneration = currentMousePressGeneration()
            settledDuringDrag = false
            clearNotifyMainOnNextDrag()
            lastDragActivityAt = .now
        }
        hideForDrag()
        scheduleDragSettleIfEligible(for: window)
    }

    func hide(ifTarget window: Window) {
        if confirmedSizeCache?.windowId == window.windowId { confirmedSizeCache = nil }
        if pendingTiledSnap?.windowId == window.windowId { pendingTiledSnap = nil }
        let wasDragged = draggedTarget === window
        if wasDragged {
            draggedTarget = nil
            draggedTargetGeneration = nil
            settledDuringDrag = false
            dragSettleJob?.cancel()
            dragSettleJob = nil
            clearNotifyMainOnNextDrag()
        }
        if target === window || (wasDragged && target == nil) { hide() }
    }

    func confirmedSize(for window: Window) -> CGSize? {
        guard let cached = confirmedSizeCache, cached.windowId == window.windowId else { return nil }
        if let macWindow = window as? MacWindow, macWindow.macApp.hasPendingFrameChange(macWindow.windowId) { return nil }
        return cached.size
    }

    func invalidateConfirmedSize(for window: Window) {
        if confirmedSizeCache?.windowId == window.windowId { confirmedSizeCache = nil }
    }

    /// The pointer starts moving well before many apps send AXMoved. Use the displayed frame, not an AX query, for
    /// title bars, resize handles, and `NSWindowShouldDragOnGesture` (`Cmd+Ctrl+Drag`). The AX notification also
    /// covers apps with custom drag regions.
    func dragBegan(_ gesture: MouseDragGesture) {
        // Clean up any leftover state from an earlier drag whose release was superseded by this new press.
        dragSettleJob?.cancel()
        dragSettleJob = nil
        settledDuringDrag = false
        pendingTiledSnap = nil
        clearNotifyMainOnNextDrag()
        if draggedTargetGeneration != gesture.generation {
            draggedTarget = nil
            draggedTargetGeneration = nil
        }

        let resolvedGestureDrag = gesture.hasWindowDragModifiers && isWindowDragOnGestureEnabled()
        let evaluatedTargetWindowId = targetRect != nil ? target?.windowId : nil
        activeDrag = ActiveDrag(
            generation: gesture.generation,
            startPoint: gesture.startPoint,
            gestureWindowDrag: resolvedGestureDrag,
            isLikelyThreeFingerDrag: gesture.isLikelyThreeFingerDrag,
            evaluatedTargetWindowId: evaluatedTargetWindowId,
        )
        lastDragActivityAt = .now
        if let draggedTarget {
            scheduleDragSettleIfEligible(for: draggedTarget)
            return
        }
        endLiveResize()
        guard let target, let frame = targetRect ?? target.fastBorderRect ?? target.borderLayoutRect else { return }
        if !resolvedGestureDrag, isResizeGrab(gesture.startPoint, frame: frame), startLiveResize(target, from: frame, hasResized: false) { return }
        guard isBorderDragStart(gesture.startPoint, frame: frame, gestureWindowDrag: resolvedGestureDrag) else { return }
        dragged(target)
    }

    /// A floating three-finger drag resumed after settling quietly: re-hide in the same display frame.
    func dragResumed(generation: UInt64) {
        guard let activeDrag, activeDrag.generation == generation,
              let window = draggedTarget, settledDuringDrag
        else { return }
        settledDuringDrag = false
        lastDragActivityAt = .now
        window.borderVisibility.invalidate()
        hideForDrag()
        scheduleDragSettleIfEligible(for: window)
    }

    func dragged(_ window: Window) {
        lastDragActivityAt = .now
        guard let macWindow = window as? MacWindow else { return }
        if isResizedLive(macWindow) {
            followLiveResize()
            return
        }
        if startLiveResizeIfPossible(macWindow) { return }
        if draggedTarget === macWindow {
            if settledDuringDrag {
                settledDuringDrag = false
                clearNotifyMainOnNextDrag()
                macWindow.borderVisibility.invalidate()
                hideForDrag()
                scheduleDragSettleIfEligible(for: macWindow)
            } else if dragSettleJob == nil {
                scheduleDragSettleIfEligible(for: macWindow)
            }
            return
        }
        guard target === macWindow || globalFocus.windowOrNil === macWindow || currentlyManipulatedWithMouseWindowId == macWindow.windowId else {
            return
        }
        draggedTarget = macWindow
        draggedTargetSize = target === macWindow ? targetRect?.size ?? liveRect(of: macWindow)?.size : liveRect(of: macWindow)?.size
        draggedTargetGeneration = activeDrag?.generation ?? currentMousePressGeneration()
        settledDuringDrag = false
        pendingTiledSnap = nil
        clearNotifyMainOnNextDrag()
        macWindow.borderVisibility.invalidate()
        hideForDrag()
        scheduleDragSettleIfEligible(for: macWindow)
    }

    func isBeingDragged(_ window: Window) -> Bool {
        if settledDuringDrag && draggedTarget === window { return false }
        if isResizedLive(window) { return false }
        // Bounded suppression while waiting for AppKit's global `.leftMouseUp` to run `resetManipulatedWithMouseIfPossible()`.
        if !window.isFloating,
           let snap = pendingTiledSnap,
           snap.windowId == window.windowId,
           currentlyManipulatedWithMouseWindowId == window.windowId,
           ContinuousClock.now < snap.suppressUntil
        {
            return true
        }
        return (draggedTarget === window || currentlyManipulatedWithMouseWindowId == window.windowId) && isLeftMouseButtonDown
    }

    /// Start the geometry read at mouse-up, in parallel with the drag-end layout. Never reuse the pre-drag slot.
    func dragEnded(upGeneration: UInt64? = nil) {
        let currentGen = currentMousePressGeneration()
        if let upGeneration {
            guard currentGen == upGeneration else { return }
            lastEndedUpGeneration = upGeneration
        } else {
            // A delayed AppKit global mouse-up from an earlier drag must never cancel a newer active press or
            // duplicate a release already handled by the event tap.
            if isLeftMouseButtonDown { return }
            if let lastEndedUpGeneration, lastEndedUpGeneration == currentGen { return }
            lastEndedUpGeneration = currentGen
        }

        let previousDraggedTarget = draggedTarget
        let wasSettled = settledDuringDrag
        draggedTarget = nil
        draggedTargetGeneration = nil
        activeDrag = nil
        settledDuringDrag = false
        dragSettleJob?.cancel()
        dragSettleJob = nil
        clearNotifyMainOnNextDrag()

        if liveResize != nil {
            liveResize?.isReleased = true
            liveResize?.changedAt = .now
            followLiveResize()
            endLiveResizeOnceSettled()
            return
        }

        // If a floating three-finger drag already settled cleanly, verify in place without flashing the border off.
        if wasSettled, let current = target, current === previousDraggedTarget, lastState != nil {
            if let (focused, id) = focusedBorderTarget(config.focusedBorder), focused === current {
                verify(current, nativeId: id, immediately: true, afterDrag: true)
            } else {
                hide()
            }
            return
        }

        // A refresh may already have hidden the border while the button was down, before the first drag event.
        guard target == nil, previousDraggedTarget != nil || currentlyManipulatedWithMouseWindowId != nil else {
            if lastState == nil && isWindowOrdered { withdraw(keepOrdered: false) }
            return
        }
        let now = ContinuousClock.now
        // The drag-end pre-layout snaps a tile into its slot. Don't flash its free-drag frame first.
        if let manipulatedId = currentlyManipulatedWithMouseWindowId,
           let focused = globalFocus.windowOrNil as? MacWindow,
           !focused.isFloating, focused.windowId == manipulatedId
        {
            pendingTiledSnap = PendingTiledSnap(
                windowId: focused.windowId,
                startedAt: now,
                suppressUntil: now + .milliseconds(150),
                confirmUntil: now + .milliseconds(500),
            )
            return
        }
        guard let (current, id) = focusedBorderTarget(config.focusedBorder),
              current === previousDraggedTarget || current.windowId == currentlyManipulatedWithMouseWindowId
        else {
            if lastState == nil && isWindowOrdered { withdraw(keepOrdered: false) }
            return
        }
        // For a short tiled drag released before AX set `currentlyManipulatedWithMouseWindowId`, still guard against
        // confirming an unsnapped free-drag frame against a stale pre-drag `appliedAt`.
        if !current.isFloating {
            pendingTiledSnap = PendingTiledSnap(
                windowId: current.windowId,
                startedAt: now,
                suppressUntil: now,
                confirmUntil: now + .milliseconds(500),
            )
        }
        current.borderVisibility.invalidate()
        update(current, nativeId: id, afterDrag: true)
    }

    func hideUnlessOwned(by pid: pid_t) {
        if let target, target.app.pid != pid { hide() }
    }

    private func withdraw(keepOrdered: Bool) {
        confirmed = nil
        targetRect = nil
        let wasVisible = lastState != nil
        lastState = nil
        guard isWindowOrdered else { return }
        if !keepOrdered {
            orderOutWindow()
            return
        }
        if wasVisible {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            borderView.layer?.isHidden = true
            CATransaction.commit()
            window.alphaValue = 0
            CATransaction.flush()
        }
        scheduleIdleOrderOutIfNeeded()
    }

    private func orderOutWindow() {
        idleOrderOutJob?.cancel()
        idleOrderOutJob = nil
        confirmed = nil
        targetRect = nil
        lastState = nil
        guard isWindowOrdered else { return }
        isWindowOrdered = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderView.layer?.isHidden = true
        CATransaction.commit()
        window.alphaValue = 0
        window.orderOut(nil)
        CATransaction.flush()
    }

    private func scheduleIdleOrderOutIfNeeded() {
        idleOrderOutJob?.cancel()
        idleOrderOutJob = nil
        // Never order out while a drag is actively suppressing the border.
        guard draggedTarget == nil, currentlyManipulatedWithMouseWindowId == nil else { return }
        idleOrderOutJob = Task.startUnstructured { @MainActor in
            defer { if !Task.isCancelled { self.idleOrderOutJob = nil } }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, self.lastState == nil, self.isWindowOrdered,
                  self.draggedTarget == nil, currentlyManipulatedWithMouseWindowId == nil
            else { return }
            self.orderOutWindow()
        }
    }

    private func scheduleDragSettleIfEligible(for window: MacWindow) {
        guard let activeDrag,
              DragSettlePolicy.shouldSettleWhileButtonHeld(
                  isFloating: window.isFloating,
                  isLikelyThreeFingerDrag: activeDrag.isLikelyThreeFingerDrag,
                  isThreeFingerDragEnabled: isThreeFingerDragEnabled(),
              )
        else { return }
        scheduleDragSettle(for: window, generation: activeDrag.generation)
    }

    private func signalMoveWake() {
        moveWakeGeneration &+= 1
        moveWakeSignal.signal()
    }

    /// The next update orders the border below the window again, even if nothing else changed. E.g. macOS raises the
    /// windows of an activated app only after AeroSpace asked it to, and the border was already ordered below the old
    /// z-position by then
    func invalidateOrder() {
        if target != nil { orderInvalidated = true }
    }

    /// Before any sample of the window, so that it can't go away unnoticed in between
    private func observeOrder(of nativeId: CGWindowID) {
        // A native tab that took over is observed too, until the refresh learns about it
        if WindowOrderObserver.shared.observedIds.first == nativeId { return }
        WindowOrderObserver.shared.observe([nativeId] + [goneWindowId].filterNotNil().filter { $0 != nativeId })
    }

    func onWindowOrderEvent(_ event: WindowOrderEvent) {
        let observedIds = WindowOrderObserver.shared.observedIds
        switch event {
            case .shown(let id):
                if goneWindowId == id {
                    goneWindowId = nil
                    if TrayMenuModel.shared.isEnabled { scheduleCancellableCompleteRefreshSession(.ax("window shown again")) }
                }
                if observedIds.contains(id), lastState == nil { updateFocusedWindowBorder() }
            case .frameChanged(let id):
                if let liveResize {
                    if liveResize.nativeId == id { followLiveResize() }
                } else if let draggedTarget, draggedTarget.macApp.nativeWindowId(of: draggedTarget.windowId) == id {
                    startLiveResizeIfPossible(draggedTarget)
                }
            case .gone(let id):
                if id == goneWindowId, id != observedIds.first { // Only hidden before, destroyed now. The border is elsewhere
                    goneWindowId = nil
                    return
                }
                guard observedIds.contains(id), let window = target ?? draggedTarget else { return }
                windowGoneJob?.cancel()
                guard lastState != nil, let rect = targetRect else { return windowGone(window, id) }
                windowGoneJob = Task.startUnstructured { @MainActor in
                    // Switching native tabs swaps one window for another in the same place. The border must not blink
                    let replacement = await fetchWindowInSamePlace(rect, ownerPid: window.app.pid, except: id)
                    guard !Task.isCancelled, self.target === window || self.draggedTarget === window else { return }
                    guard let replacement else { return self.windowGone(window, id) }
                    if let first = observedIds.first { WindowOrderObserver.shared.observe([first, replacement]) }
                }
        }
    }

    private func liveRect(of window: MacWindow) -> Rect? {
        guard let nativeId = window.macApp.nativeWindowId(of: window.windowId), nativeId != kCGNullWindowID else { return nil }
        observeOrder(of: nativeId)
        return WindowOrderObserver.shared.currentRect(of: nativeId)
    }

    private func isResizedLive(_ window: Window) -> Bool {
        guard let liveResize, liveResize.window === window else { return false }
        return liveResize.isReleased || liveResize.generation == currentMousePressGeneration()
    }

    /// The edge of the tile was grabbed, or the dragged window changed its size
    @discardableResult
    private func startLiveResizeIfPossible(_ window: MacWindow) -> Bool {
        guard isLeftMouseButtonDown, eligibleBorderTarget(config.focusedBorder)?.0 === window, let rect = liveRect(of: window) else { return false }
        let isEdgeGrabbed = windowGrabbedByEdge().map { $0 == window.macApp.nativeWindowId(of: window.windowId) } ?? false
        let hasResized = draggedTarget === window && draggedTargetSize.map { $0 != rect.size } ?? false
        return (isEdgeGrabbed || hasResized) && startLiveResize(window, from: rect, hasResized: true)
    }

    private func startLiveResize(_ window: MacWindow, from startRect: Rect, hasResized: Bool) -> Bool {
        guard liveRect(of: window) != nil, let nativeId = window.macApp.nativeWindowId(of: window.windowId) else { return false }
        reorderJob?.cancel()
        reorderJob = nil
        dragSettleJob?.cancel()
        dragSettleJob = nil
        settledDuringDrag = false
        pendingTiledSnap = nil
        draggedTarget = nil
        draggedTargetGeneration = nil
        liveResizeEndJob?.cancel()
        liveResize = LiveResize(
            window: window,
            nativeId: nativeId,
            generation: currentMousePressGeneration(),
            startRect: startRect,
            hasResized: hasResized,
            changedAt: .now,
            lastRect: startRect,
        )
        followLiveResize()
        return true
    }

    private func followLiveResize() {
        guard let resize = liveResize, let window = resize.window,
              let rect = WindowOrderObserver.shared.currentRect(of: resize.nativeId) else { return }
        if !resize.hasResized {
            if rect == resize.startRect { return }
            if rect.size == resize.startRect.size {
                endLiveResize()
                if !resize.isReleased { dragged(window) }
                return
            }
            liveResize?.hasResized = true
        }
        var slack = ResizeSlack.none
        if rect != resize.lastRect {
            let now = ContinuousClock.now
            let interval = now - resize.changedAt
            if !resize.isReleased { slack = .after(step: resize.lastRect, rect, interval: interval) }
            liveResize?.changedAt = now
            liveResize?.lastRect = rect
            resizeSlackJob?.cancel()
            resizeSlackJob = slack == .none ? nil : Task.startUnstructured { @MainActor in
                try? await Task.sleep(for: ResizeSlack.duration(interval: interval))
                if Task.isCancelled { return }
                self.resizeSlackJob = nil
                self.followLiveResize()
            }
        } else if resizeSlackJob != nil {
            return // The same step again
        }
        target = window
        confirmed = (window.borderLayoutRect, rect)
        confirmedSizeCache = (window.windowId, rect.size)
        window.borderVisibility = .visible
        show(around: rect, belowNativeWindowId: resize.nativeId, floating: window.isFloating, isResizing: true, slack: slack)
    }

    private func endLiveResize() {
        liveResize = nil
        resizeSlackJob?.cancel()
        resizeSlackJob = nil
        liveResizeEndJob?.cancel()
        liveResizeEndJob = nil
    }

    private func endLiveResizeOnceSettled() {
        liveResizeEndJob?.cancel()
        let releasedAt = ContinuousClock.now
        liveResizeEndJob = Task.startUnstructured { @MainActor in
            while !Task.isCancelled, let resize = self.liveResize, let window = resize.window {
                let isPending = window.macApp.hasPendingFrameChange(window.windowId) || currentlyManipulatedWithMouseWindowId == window.windowId
                let now = ContinuousClock.now
                if LiveResizePolicy.isSettled(releasedAt: releasedAt, changedAt: resize.changedAt, isFramePending: isPending, now: now) { break }
                try? await Task.sleep(for: LiveResizePolicy.checkInterval)
            }
            if Task.isCancelled { return }
            self.endLiveResize()
            // The usual check of the final frame and order, with the border in place
            self.invalidateOrder()
            updateFocusedWindowBorder()
        }
    }

    private func windowGone(_ window: MacWindow, _ nativeId: CGWindowID) {
        // Not destroyed for sure: it can come back. Until then, no sample confirms it
        window.invalidateVisibility()
        Task.startUnstructured { @MainActor in
            // A minimized window goes away too, slightly before macOS tells that it's minimized. A refresh follows that,
            // and the hiding of an app, anyway
            try? await Task.sleep(for: .milliseconds(50))
            guard TrayMenuModel.shared.isEnabled, window.borderVisibility.canVerify, !window.macApp.isAppHidden else { return }
            self.goneWindowId = nativeId
            scheduleCancellableCompleteRefreshSession(.ax("window gone"))
        }
    }

    func restored(_ window: MacWindow, rect: Rect) {
        guard target === window, let (current, id) = focusedBorderTarget(config.focusedBorder), current === window else { return }
        confirmed = (window.borderLayoutRect, rect)
        confirmedSizeCache = (window.windowId, rect.size)
        show(around: rect, belowNativeWindowId: id, floating: window.isFloating)
        orderInvalidated = false
        verify(window, nativeId: id, immediately: false)
    }

    /// An AX move may arrive while a border check is sleeping or after the last restore check.
    /// Moves matching our own frame don't trigger a refresh.
    func movedWhileWaiting(_ window: MacWindow) {
        guard target === window, window.cornerRestore == nil else { return }
        if reorderJob != nil {
            if lastState == nil { signalMoveWake() }
            return
        }
        guard let (current, id) = focusedBorderTarget(config.focusedBorder), current === window else { return }
        verify(window, nativeId: id, immediately: true)
    }

    private func matchesActiveDrag(for window: MacWindow, liveRect: Rect) -> Bool {
        guard let activeDrag, draggedTarget == nil,
              activeDrag.evaluatedTargetWindowId != window.windowId,
              isLeftMouseButtonDown, currentMousePressGeneration() == activeDrag.generation
        else { return false }
        return isBorderDragStart(activeDrag.startPoint, frame: liveRect, gestureWindowDrag: activeDrag.gestureWindowDrag)
    }

    fileprivate func update(_ window: MacWindow, nativeId: CGWindowID, afterDrag: Bool = false) {
        let changed = target !== window
        if changed {
            reorderJob?.cancel()
            reorderJob = nil
            target = window
            confirmed = nil
            windowGoneJob?.cancel()
            if liveResize?.window !== window { endLiveResize() }
        }
        observeOrder(of: nativeId)
        if isResizedLive(window) {
            followLiveResize()
            return
        }
        // A returning workspace has one check for all its windows. Don't order against a predicted slot in the meantime.
        if let restore = window.cornerRestore {
            // A cancelled layout may have queued the frame and never reached the batch at the end of the session.
            if !restore.started { CornerRestore.verify([window]) }
            withdraw(keepOrdered: true)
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
            withdraw(keepOrdered: true)
        }
        // Activation, unhide and AX focus events often land together. Don't cancel an in-flight first sample for
        // the same window: its first successful presentation always orders the border anyway.
        if changed || (orderInvalidated && lastState != nil) || (reorderJob == nil && (needsSample || orderInvalidated)) {
            verify(window, nativeId: nativeId, immediately: needsSample || orderInvalidated, afterDrag: afterDrag)
        } else if reorderJob == nil, previous?.frame != lastState?.frame {
            // A resize alone doesn't raise the window. Check for e.g. a clamped size once, without reordering it.
            verify(window, nativeId: nativeId, immediately: false, resizeOnly: true)
        }
        orderInvalidated = false
    }

    private func show(around rect: Rect, belowNativeWindowId: UInt32, floating: Bool, reorder: Bool = false, isResizing: Bool = false, slack: ResizeSlack = .none) {
        guard let target else { return }
        let cfg = config.focusedBorder
        let color = floating ? cfg.floatingColor ?? cfg.color : cfg.color
        let width = CGFloat(cfg.width)
        targetRect = rect
        let geometry = target.borderGeometry(around: rect, width: width, isResizing: isResizing)
        // On top of the window, a wider stroke would hide its content
        let slack = geometry.drawAbove ? .none : slack
        let bounds = Rect(
            topLeftX: geometry.bounds.minX - slack.left,
            topLeftY: geometry.bounds.minY - slack.top,
            width: geometry.bounds.width + slack.left + slack.right,
            height: geometry.bounds.height + slack.top + slack.bottom,
        )
        // AX coordinates have the origin in the top left corner of the main monitor. AppKit has it in the bottom left corner
        let frame = NSRect(
            x: bounds.minX,
            y: mainMonitorInfo.height - bounds.maxY,
            width: bounds.width,
            height: bounds.height,
        )
        let needsReveal = lastState == nil || !isWindowOrdered || window.alphaValue < 1
        let state = FocusedBorderState(frame: frame, color: color, width: cfg.width, radius: cfg.radius,
                                       belowNativeWindowId: belowNativeWindowId, drawAbove: geometry.drawAbove, extraStroke: slack.stroke)
        let changes = FocusedBorderChanges(from: needsReveal ? nil : lastState, to: state, orderInvalidated: reorder)
        if changes.isEmpty { return }
        idleOrderOutJob?.cancel()
        idleOrderOutJob = nil
        let previous = lastState
        lastState = state
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if changes.contains(.style) {
            borderView.setStyle(color: color.nsColor.cgColor, width: width, radius: CGFloat(cfg.radius), extraStroke: slack.stroke)
        }
        // The content view follows the size of the window, and its layer follows the size of the view
        if changes.contains(.frame) { window.setFrame(frame, display: false) }
        if !isResizing || needsReveal || previous?.belowNativeWindowId != belowNativeWindowId || previous?.drawAbove != geometry.drawAbove {
            window.order(geometry.drawAbove ? .above : .below, relativeTo: Int(belowNativeWindowId))
        }
        borderView.layer?.isHidden = false
        CATransaction.commit()
        if needsReveal {
            // Flush geometry/layer changes while alpha is 0 so an old frame can never flash before revealing.
            CATransaction.flush()
            window.alphaValue = 1
        }
        isWindowOrdered = true
        CATransaction.flush()
    }

    private func scheduleDragSettle(for window: MacWindow, generation: UInt64) {
        dragSettleJob?.cancel()
        dragSettleJob = Task.startUnstructured { @MainActor in
            defer { if !Task.isCancelled { self.dragSettleJob = nil } }
            while !Task.isCancelled {
                guard self.activeDrag?.generation == generation,
                      currentMousePressGeneration() == generation,
                      self.draggedTarget === window,
                      window.isFloating,
                      self.lastState == nil
                else { return }
                let lastInput = latestMouseDragTimestamp(forGeneration: generation)
                let lastActivity = maxInstant(self.lastDragActivityAt, lastInput)
                let deadline = lastActivity + DragSettlePolicy.quietInterval
                if ContinuousClock.now < deadline {
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    continue
                }
                await self.restoreSettledFloatingDrag(window, generation: generation, quietSince: lastActivity)
                return
            }
        }
    }

    private func restoreSettledFloatingDrag(_ window: MacWindow, generation: UInt64, quietSince: ContinuousClock.Instant) async {
        guard let nativeId = window.macApp.nativeWindowId(of: window.windowId), nativeId != kCGNullWindowID else { return }
        let sampledAt = ContinuousClock.now
        let snapshots = await fetchWindowSnapshots([nativeId], expected: nil)
        guard !Task.isCancelled,
              activeDrag?.generation == generation,
              currentMousePressGeneration() == generation,
              draggedTarget === window,
              window.isFloating,
              lastState == nil
        else { return }
        let latestActivity = maxInstant(lastDragActivityAt, latestMouseDragTimestamp(forGeneration: generation))
        if latestActivity > quietSince {
            scheduleDragSettle(for: window, generation: generation)
            return
        }
        guard let snapshots else {
            withdraw(keepOrdered: false)
            return
        }
        guard let snapshot = snapshots[nativeId],
              snapshot.placement(for: window.app.pid, on: globalUnsortedMonitorInfos.map(\.visibleRect)) == .visible,
              let (eligible, eligibleId) = eligibleBorderTarget(config.focusedBorder),
              eligible === window, eligibleId == nativeId,
              window.macApp.canConfirmBorder(window.windowId, rect: snapshot.rect, sampledAt: sampledAt)
        else { return }
        guard armNotifyMainOnNextDrag(forGeneration: generation, ifLastDragAtMost: quietSince) else {
            scheduleDragSettle(for: window, generation: generation)
            return
        }
        settledDuringDrag = true
        target = window
        confirmed = (window.borderLayoutRect, snapshot.rect)
        confirmedSizeCache = (window.windowId, snapshot.rect.size)
        window.borderVisibility = .visible
        show(around: snapshot.rect, belowNativeWindowId: nativeId, floating: true, reorder: true)
    }

    /// Some apps raise themselves well after activation. Keep the retries tied to the target, not to a particular
    /// frame or style. A hide or target change cancels the job, including a WindowServer reply already in flight.
    private func verify(
        _ window: MacWindow,
        nativeId: CGWindowID,
        immediately: Bool,
        resizeOnly: Bool = false,
        afterDrag: Bool = false,
    ) {
        reorderJob?.cancel()
        let isAfterDrag = afterDrag || draggedTarget === window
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
                result = await self.check(window, nativeId: nativeId, reorder: !resizeOnly, afterDrag: isAfterDrag)
                if Task.isCancelled { return }
                if delay == .zero, result == .settling, self.lastState == nil {
                    result = await self.settlePendingFrame(window, nativeId: nativeId, reorder: !resizeOnly, afterDrag: isAfterDrag)
                    if Task.isCancelled { return }
                }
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

    /// Wake immediately on whichever arrives first: `setAxFrame` completion, `AXMoved`/`AXResized`, or bounded probes.
    private func settlePendingFrame(
        _ window: MacWindow,
        nativeId: CGWindowID,
        reorder: Bool,
        afterDrag: Bool,
    ) async -> BorderCheck {
        var result = BorderCheck.settling
        var wasPending = window.macApp.isFramePending(window.windowId)
        let frameWatcher: Task<Void, Never>? = wasPending
            ? Task.startUnstructured { @MainActor in
                await MacApp.waitForFrames(of: [window], timeout: SettlingCheckSchedule.maxFrameWait)
                if !Task.isCancelled { self.signalMoveWake() }
            }
            : nil
        defer { frameWatcher?.cancel() }

        var anchor = ContinuousClock.now
        var probeIndex = 0
        let overallDeadline = anchor + SettlingCheckSchedule.maxFrameWait
        while !Task.isCancelled, result == .settling, lastState == nil {
            let isPendingNow = window.macApp.isFramePending(window.windowId)
            if wasPending && !isPendingNow {
                // Frame job just finished: restart post-apply probe offsets from completion.
                wasPending = false
                anchor = ContinuousClock.now
                probeIndex = 0
            }
            let appliedAt = window.macApp.frameAppliedAt(window.windowId)
            let now = ContinuousClock.now
            let deadline: ContinuousClock.Instant? = if isPendingNow {
                now < overallDeadline ? min(now + .milliseconds(16), overallDeadline) : nil
            } else {
                SettlingCheckSchedule.nextDeadline(
                    probeIndex: probeIndex,
                    anchor: anchor,
                    appliedAt: appliedAt,
                    now: now,
                )
            }
            guard let deadline else { break }
            if !isPendingNow { probeIndex += 1 }
            let generationBeforeWait = moveWakeGeneration
            let timeout = max(.zero, now.duration(to: deadline))
            if timeout > .zero {
                await moveWakeSignal.wait(
                    until: { self.moveWakeGeneration != generationBeforeWait || self.lastState != nil },
                    timeout: timeout,
                )
            }
            if Task.isCancelled || lastState != nil { return .complete }
            result = await check(window, nativeId: nativeId, reorder: reorder, afterDrag: afterDrag)
        }
        return result
    }

    private enum BorderCheck { case complete, settling, overview }

    private func check(_ window: MacWindow, nativeId: CGWindowID, reorder: Bool, afterDrag: Bool = false) async -> BorderCheck {
        let layout = window.borderLayoutRect
        let frame = lastState?.frame
        let sampledAt = ContinuousClock.now
        // The pre-drag layout is known to be stale for floating windows. For snapped tiles, `layout` is the new slot.
        let expected: Rect? = targetRect ?? (afterDrag && window.isFloating ? nil : layout)
        let snapshots = await fetchWindowSnapshots([nativeId], expected: expected)
        guard !Task.isCancelled, target === window else { return .complete }
        guard let (current, id) = focusedBorderTarget(config.focusedBorder), current === window, id == nativeId else {
            if let focused = eligibleBorderTarget(config.focusedBorder)?.0, isBeingDragged(focused) {
                suppressForDrag(focused)
            } else {
                hide()
            }
            return .complete
        }
        guard let snapshots else {
            withdraw(keepOrdered: false)
            return .overview
        }
        guard lastState?.frame == frame else { return .settling }
        guard let snapshot = snapshots[nativeId], snapshot.placement(for: window.app.pid, on: globalUnsortedMonitorInfos.map(\.visibleRect)) == .visible else {
            window.borderVisibility.invalidate()
            withdraw(keepOrdered: false)
            return .complete
        }
        if matchesActiveDrag(for: window, liveRect: snapshot.rect) {
            dragged(window)
            return .complete
        }
        // The layout running alongside a drop can have learned this exact frame while the read was in flight.
        let latest = window.borderLayoutRect
        guard (latest == layout || latest == snapshot.rect),
              window.macApp.canConfirmBorder(window.windowId, rect: snapshot.rect, sampledAt: sampledAt) else { return .settling }
        if let snap = pendingTiledSnap, snap.windowId == window.windowId {
            if sampledAt < snap.confirmUntil {
                guard canConfirmBorderAfterTiledDrag(
                    observedRect: snapshot.rect,
                    layoutRect: latest,
                    settledRect: window.macApp.settledRect(window.windowId),
                    appliedAt: window.macApp.frameAppliedAt(window.windowId),
                    dragEndedAt: snap.startedAt,
                ) else { return .settling }
            }
            pendingTiledSnap = nil
        }
        confirmed = (latest, snapshot.rect)
        confirmedSizeCache = (window.windowId, snapshot.rect.size)
        window.borderVisibility = .visible
        show(around: snapshot.rect, belowNativeWindowId: nativeId, floating: window.isFloating, reorder: reorder)
        return .complete
    }
}

/// Prevent a short tiled drag (released before AX registers manipulation) from flashing a border around the
/// unsnapped free-drag rect when `MacApp.canConfirmBorder` would otherwise accept a stale pre-drag `appliedAt`.
func canConfirmBorderAfterTiledDrag(
    observedRect: Rect,
    layoutRect: Rect?,
    settledRect: Rect?,
    appliedAt: ContinuousClock.Instant?,
    dragEndedAt: ContinuousClock.Instant,
) -> Bool {
    if let layoutRect, observedRect == layoutRect { return true }
    if let settledRect, observedRect == settledRect { return true }
    if let appliedAt, appliedAt >= dragEndedAt { return true }
    return false
}

private func maxInstant(_ a: ContinuousClock.Instant, _ b: ContinuousClock.Instant?) -> ContinuousClock.Instant {
    guard let b else { return a }
    return b > a ? b : a
}

private func isWindowDragOnGestureEnabled() -> Bool {
    CFPreferencesCopyValue(
        "NSWindowShouldDragOnGesture" as CFString,
        kCFPreferencesAnyApplication,
        kCFPreferencesCurrentUser,
        kCFPreferencesAnyHost,
    ) as? Bool == true
}

private func isThreeFingerDragEnabled() -> Bool {
    CFPreferencesCopyAppValue("TrackpadThreeFingerDrag" as CFString, "com.apple.AppleMultitouchTrackpad" as CFString) as? Bool == true ||
        CFPreferencesCopyAppValue("TrackpadThreeFingerDrag" as CFString, "com.apple.driver.AppleBluetoothMultitouch.trackpad" as CFString) as? Bool == true
}

/// While macOS's Three-Finger Drag holds `leftMouseDown` for ~660 ms after fingers lift, restore a floating window's
/// border once drag input and AX geometry notifications have been quiet.
enum DragSettlePolicy {
    static let quietInterval: Duration = .milliseconds(100)
    static let maxThreeFingerFirstDragDeltaNs: UInt64 = 3_000_000

    static func shouldSettleWhileButtonHeld(
        isFloating: Bool,
        isLikelyThreeFingerDrag: Bool,
        isThreeFingerDragEnabled: Bool,
    ) -> Bool {
        isFloating && isLikelyThreeFingerDrag && isThreeFingerDragEnabled
    }
}

/// Bounded probe offsets after a frame job applies (or when an unverified tile is still settling),
/// before falling back to the 100 ms clamp grace period.
enum SettlingCheckSchedule {
    static let postApplyProbeDelays: [Duration] = [
        .milliseconds(8),
        .milliseconds(16),
        .milliseconds(24),
        .milliseconds(40),
    ]
    static let clampConfirmationDelay: Duration = .milliseconds(102)
    static let maxFrameWait: Duration = .milliseconds(250)

    static func nextDeadline(
        probeIndex: Int,
        anchor: ContinuousClock.Instant,
        appliedAt: ContinuousClock.Instant?,
        now: ContinuousClock.Instant,
    ) -> ContinuousClock.Instant? {
        if probeIndex < postApplyProbeDelays.count {
            let probe = anchor + postApplyProbeDelays[probeIndex]
            if let appliedAt {
                return min(probe, appliedAt + clampConfirmationDelay)
            }
            return probe
        }
        guard let appliedAt else { return nil }
        let clampDeadline = appliedAt + clampConfirmationDelay
        return now < clampDeadline ? clampDeadline : nil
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
/// When macOS's `NSWindowShouldDragOnGesture` (`Cmd+Ctrl+Drag`) is active, dragging anywhere inside the
/// window moves it.
func isBorderDragStart(_ point: CGPoint, frame: Rect, gestureWindowDrag: Bool = false) -> Bool {
    let edge: CGFloat = 12
    guard point.x >= frame.minX - edge, point.x <= frame.maxX + edge,
          point.y >= frame.minY - edge, point.y <= frame.maxY + edge else { return false }
    if gestureWindowDrag,
       point.x >= frame.minX, point.x <= frame.maxX,
       point.y >= frame.minY, point.y <= frame.maxY
    {
        return true
    }
    return point.y <= frame.minY + 64 || point.y >= frame.maxY - edge ||
        point.x <= frame.minX + edge || point.x >= frame.maxX - edge
}

/// Whether macOS resizes the window by a drag from `point`, rather than moves it. If it's wrong about a point just inside
/// the window, the first change of the window tells
func isResizeGrab(_ point: CGPoint, frame: Rect) -> Bool {
    let (inside, outside): (CGFloat, CGFloat) = (5, 12)
    guard point.x >= frame.minX - outside, point.x <= frame.maxX + outside,
          point.y >= frame.minY - outside, point.y <= frame.maxY + outside else { return false }
    return point.x <= frame.minX + inside || point.x >= frame.maxX - inside ||
        point.y <= frame.minY + inside || point.y >= frame.maxY - inside
}

enum LiveResizePolicy {
    static let checkInterval: Duration = .milliseconds(50)
    /// Some apps tell about the last steps of a resize well after the release
    static let quietInterval: Duration = .milliseconds(300)
    static let maxTail: Duration = .seconds(2)

    static func isSettled(
        releasedAt: ContinuousClock.Instant,
        changedAt: ContinuousClock.Instant,
        isFramePending: Bool,
        now: ContinuousClock.Instant,
    ) -> Bool {
        if now - releasedAt >= maxTail { return true }
        return !isFramePending && now - changedAt >= quietInterval
    }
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
    var extraStroke: CGFloat = 0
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
        if old.color != new.color || old.width != new.width || old.radius != new.radius || old.extraStroke != new.extraStroke { changes.insert(.style) }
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
    func setStyle(color: CGColor, width: CGFloat, radius: CGFloat, extraStroke: CGFloat) {
        guard let layer else { return }
        layer.backgroundColor = nil
        layer.borderColor = color
        layer.borderWidth = width + extraStroke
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
        if let focused = eligibleBorderTarget(cfg)?.0, border.isBeingDragged(focused) {
            border.suppressForDrag(focused)
        } else {
            border.hide()
        }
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
    guard let (window, nativeWindowId) = eligibleBorderTarget(cfg),
          !FocusedWindowBorder.shared.isBeingDragged(window)
    else { return nil }
    return (window, nativeWindowId)
}

@MainActor private func eligibleBorderTarget(_ cfg: FocusedBorderConfig) -> (MacWindow, UInt32)? {
    guard cfg.isEnabled, TrayMenuModel.shared.isEnabled,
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
