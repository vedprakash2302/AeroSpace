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

/// Only reusable while the same native window is being observed. A layout can catch up to a
/// user-driven resize after the border has already been verified at the new position.
struct ConfirmedBorderFrame {
    let nativeId: CGWindowID
    let layout: Rect?
    let rect: Rect
    private let checkedAt: ContinuousClock.Instant

    init(_ nativeId: CGWindowID, layout: Rect?, rect: Rect, now: ContinuousClock.Instant = .now) {
        self.nativeId = nativeId
        self.layout = layout
        self.rect = rect
        checkedAt = now
    }

    func matches(_ id: CGWindowID, layout current: Rect?) -> Bool {
        nativeId == id && (current == layout || current == rect)
    }

    /// An alpha change need not emit an order or frame notification. Recheck on the next refresh,
    /// coalescing bursts of events without scheduling any work while idle.
    func nextVisibilityCheck(now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant {
        max(now, checkedAt + .milliseconds(16))
    }

    static func matchesObservation(_ rect: Rect, live: Rect?) -> Bool {
        guard let live else { return false }
        return RequestedFrame(topLeft: rect.topLeftCorner, size: rect.size).matches(live)
    }
}

/// A focus reply can identify the next tile before the closed tile has been removed from the tree.
/// Hold only that workspace's tiled border until layout runs. A cancelled layout mustn't strand it.
@MainActor struct PendingTileRemoval {
    private weak var workspace: Workspace?
    private weak var removed: Window?
    let deadline: ContinuousClock.Instant

    init?(_ window: Window, now: ContinuousClock.Instant = .now) {
        guard window.parent is TilingContainer, let workspace = window.nodeWorkspace else { return nil }
        self.workspace = workspace
        removed = window
        deadline = now + .milliseconds(250)
    }

    func holds(_ window: Window, now: ContinuousClock.Instant = .now) -> Bool {
        guard now < deadline, let workspace else { return false }
        return window !== removed && window.parent is TilingContainer && window.nodeWorkspace === workspace
    }

    func resolved(by layout: Workspace, now: ContinuousClock.Instant = .now) -> Bool {
        if now >= deadline { return true }
        guard workspace === layout else { return false }
        // An optimistic layout can still give the disappearing window its old slot.
        guard let removed, removed.lifeStatus.isInhabited, removed.parent is TilingContainer else { return true }
        return removed.nodeWorkspace !== layout
    }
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
    private var focusChangedAt: ContinuousClock.Instant?
    private var commandResize: FloatingResizeRequest?
    private weak var draggedTarget: MacWindow?
    private var draggedTargetGeneration: UInt64? = nil
    private var dragMotion = BorderDragMotion()
    private var activeDrag: ActiveDrag? = nil
    /// Last release generation handled by `dragEnded`, deduplicating tap + AppKit global monitor deliveries.
    private var lastEndedUpGeneration: UInt64? = nil
    /// Bounded window after a tiled drag ends before AX/layout snaps the tile back into its slot.
    private var pendingTiledSnap: PendingTiledSnap? = nil
    /// The window stopped changing and the border returned before macOS delivered mouse-up.
    private var settledDuringDrag = false
    private var lastDragActivityAt: ContinuousClock.Instant = .now
    private var dragSettleJob: Task<Void, Never>? = nil
    private var confirmed: ConfirmedBorderFrame?
    private var checkingOverview = false
    private var awaitingOrderIn: CGWindowID?
    /// Single source of truth for zero-IPC popup gesture sizing on mouse-down; invalidated on resize/hide.
    private var confirmedSizeCache: (windowId: OpaqueWindowId, size: CGSize)? = nil
    /// The focused window may have been raised since the border was ordered, leaving the border behind other windows.
    /// See: invalidateOrder
    private var orderInvalidated = false
    private var reorderJob: Task<Void, Never>? = nil
    private var windowGoneJob: Task<Void, Never>? = nil
    private var tabReplacement: CGWindowID?
    private var pendingTileRemoval: PendingTileRemoval?
    private var movingRect: Rect?
    /// The last window that went away with the border on it. An app doesn't always tell that it shows its window again
    private var goneWindowId: CGWindowID? = nil
    private let moveWakeSignal = AwaitableSignal()
    private var moveWakeGeneration: UInt64 = 0

    private struct ActiveDrag {
        let generation: UInt64
        let startPoint: CGPoint
        let gestureWindowDrag: Bool
        /// Target already evaluated against a live `targetRect` when `dragBegan` ran; never re-evaluated during text selection.
        let evaluatedTargetWindowId: OpaqueWindowId?
    }

    private struct PendingTiledSnap {
        let windowId: OpaqueWindowId
        let startedAt: ContinuousClock.Instant
        let suppressUntil: ContinuousClock.Instant
        let confirmUntil: ContinuousClock.Instant

        init(_ windowId: OpaqueWindowId, startedAt: ContinuousClock.Instant, waitForLayout: Bool) {
            self.windowId = windowId
            self.startedAt = startedAt
            suppressUntil = waitForLayout ? startedAt + .milliseconds(150) : startedAt
            confirmUntil = startedAt + .milliseconds(500)
        }
    }

    private init() {}

    func hide() {
        cancelDisappearanceCheck()
        movingRect = nil
        target = nil
        focusChangedAt = nil
        commandResize = nil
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
        draggedTarget = nil
        draggedTargetGeneration = nil
        dragMotion = BorderDragMotion()
        activeDrag = nil
        pendingTiledSnap = nil
        settledDuringDrag = false
        dragSettleJob?.cancel()
        dragSettleJob = nil
        clearNotifyMainOnNextDrag()
    }

    /// Keep the overlay ordered during a drag so it can reappear without an orderOut/orderIn round trip.
    fileprivate func hideForDrag() {
        cancelDisappearanceCheck()
        movingRect = nil
        target = nil
        focusChangedAt = nil
        commandResize = nil
        orderInvalidated = false
        reorderJob?.cancel()
        reorderJob = nil
        withdraw(keepOrdered: true, fadeBackIn: true)
    }

    /// If the preceding key press has just applied, the old frame can still be on screen. Let
    /// its commit wake this press before resorting to an AX query behind the previous one.
    func startingFrameForResize(_ window: MacWindow) async -> Rect? {
        if let frame = currentFrameForResize(window) { return frame }
        guard target === window, let commandResize, commandResize.pendingFrame == nil,
              let applied = window.macApp.frameAppliedAt(window.windowId),
              window.macApp.appliedFrameForResize(window.windowId) != nil else { return nil }
        let remaining = applied + .milliseconds(18) - .now
        guard remaining > .zero else { return nil }
        await moveWakeSignal.wait(until: {
            self.commandResize !== commandResize || self.currentFrameForResize(window) != nil
        }, timeout: remaining)
        return currentFrameForResize(window)
    }

    /// The displayed frame can replace an AX read only while the same window is under observation
    /// and WindowServer still has it at exactly that frame. Repeats can arrive during the fade.
    func currentFrameForResize(_ window: MacWindow, completing resize: FloatingResizeRequest? = nil) -> Rect? {
        guard target === window, window.isFloating, window.cornerRestore == nil, draggedTarget == nil,
              !checkingOverview, movingRect == nil, windowGoneJob == nil, tabReplacement == nil,
              !window.macApp.hasPendingFrameChange(window.windowId),
              let (current, id) = focusedBorderTarget(config.focusedBorder), current === window,
              goneWindowId != id, awaitingOrderIn != id else { return nil }
        let expected: Rect?
        if let resize {
            guard commandResize === resize, window.macApp.frameAppliedAt(window.windowId) != nil else { return nil }
            expected = resize.pendingFrame
        } else if window.borderVisibility == .visible, confirmed?.matches(id, layout: window.borderLayoutRect) == true {
            expected = confirmed?.rect
        } else if let commandResize, commandResize.pendingFrame == nil {
            // A repeat can beat both the next layout and the batch of AX move notifications.
            expected = window.macApp.appliedFrameForResize(window.windowId)
        } else {
            return nil
        }
        guard let expected, window.macApp.canConfirmBorder(window.windowId, rect: expected, sampledAt: .now),
              WindowOrderObserver.shared.currentRect(of: id) == expected else { return nil }
        return expected
    }

    /// AX can finish before WindowServer commits the new frame. Wait for the existing notifications
    /// alongside the app's size reply. Only an exact match can end a slow AX read early.
    func waitForResizeConfirmation(_ window: MacWindow, _ resize: FloatingResizeRequest) async -> CGSize? {
        guard let nativeId = window.macApp.nativeWindowId(of: window.windowId),
              WindowOrderObserver.shared.observedIds.first == nativeId,
              window.macApp.frameAppliedAt(window.windowId) != nil else { return nil }
        await moveWakeSignal.wait(until: {
            self.commandResize !== resize || self.currentFrameForResize(window, completing: resize) != nil
        }, timeout: .milliseconds(40))
        guard !Task.isCancelled, let frame = currentFrameForResize(window, completing: resize) else { return nil }
        resize.preferObservation = true
        return frame.size
    }

    /// A centred resize moves all four edges at once. Hide the old outline before the first AX write,
    /// and replace any delayed order check with a fresh confirmation of the new frame. Repeated commands
    /// restart the quiet interval without delaying the resize itself.
    func willResizeFloatingWindow(_ window: Window, to frame: Rect) -> FloatingResizeRequest? {
        guard let target, target === window, target.isFloating, draggedTarget == nil, target.cornerRestore == nil,
              let (focused, id) = focusedBorderTarget(config.focusedBorder), focused === target
        else { return nil }
        let resize = FloatingResizeRequest(frame, previous: commandResize)
        commandResize = resize
        movingRect = nil
        target.borderVisibility.invalidate()
        confirmedSizeCache = nil
        withdraw(keepOrdered: true, fadeBackIn: true)
        verify(target, nativeId: id, immediately: true, notBefore: resize.revealAt)
        return resize
    }

    /// A slow size read can finish after another key press or a focus change. Only the current command
    /// can release the guard against an intermediate, not-yet-centred frame.
    func didResizeFloatingWindow(_ resize: FloatingResizeRequest) {
        guard commandResize === resize else { return }
        resize.finish()
        if lastState == nil, .now >= resize.revealAt,
           let (focused, id) = focusedBorderTarget(config.focusedBorder), focused === target
        {
            verify(focused, nativeId: id, immediately: true)
        }
    }

    /// Center, fill, restore and pop-up placement issue one frame request. Unlike `resize`, there is
    /// no second centering step. Still wait for WindowServer to confirm where the window ended up.
    func willPlaceFloatingWindow(_ window: MacWindow, at frame: Rect) {
        guard target === window, targetRect != frame else { return }
        willResizeFloatingWindow(window, to: frame)?.finish()
    }

    /// Called when an eligible focused window is already being manipulated (e.g. an unfocused floating window whose
    /// `AXMoved` arrived before it became `target`), ensuring drag ownership and 3-finger settle are established.
    fileprivate func suppressForDrag(_ window: MacWindow) {
        // A released tile can still be waiting for the snap layout. Keep its confirmation guard in place.
        if pendingTiledSnap?.windowId == window.windowId, !isLeftMouseButtonDown { return hideForDrag() }
        if draggedTarget !== window {
            beginDragging(window)
            return
        }
        hideForDrag()
        scheduleDragSettleIfEligible(for: window)
    }

    func hide(ifTarget window: Window) {
        if let window = window as? MacWindow, target === window || draggedTarget === window,
           window.borderVisibility == .destroyed || window.borderVisibility == .minimized
        {
            pendingTileRemoval = PendingTileRemoval(window)
        }
        if confirmedSizeCache?.windowId == window.windowId { confirmedSizeCache = nil }
        if pendingTiledSnap?.windowId == window.windowId { pendingTiledSnap = nil }
        let wasDragged = draggedTarget === window
        if wasDragged {
            draggedTarget = nil
            draggedTargetGeneration = nil
            dragMotion = BorderDragMotion()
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
            dragMotion = BorderDragMotion()
        }

        let resolvedGestureDrag = gesture.hasWindowDragModifiers && isWindowDragOnGestureEnabled()
        let evaluatedTargetWindowId = targetRect != nil ? target?.windowId : nil
        activeDrag = ActiveDrag(
            generation: gesture.generation,
            startPoint: gesture.startPoint,
            gestureWindowDrag: resolvedGestureDrag,
            evaluatedTargetWindowId: evaluatedTargetWindowId,
        )
        lastDragActivityAt = .now
        if let draggedTarget {
            if isResizeStart(for: draggedTarget, frame: draggedTarget.borderLayoutRect) { dragMotion.grabbedEdge = true }
            scheduleDragSettleIfEligible(for: draggedTarget)
            return
        }
        guard let target, let frame = targetRect ?? liveRect(of: target) ?? target.borderLayoutRect else { return }
        guard isBorderDragStart(gesture.startPoint, frame: frame, gestureWindowDrag: resolvedGestureDrag) else { return }
        dragged(target)
    }

    /// The event tap reports resumed input before the next geometry change.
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
        guard let macWindow = window as? MacWindow else { return }
        if draggedTarget === macWindow {
            // AX and WindowServer can report the same step at different times. Only actual movement should
            // push out the deadline or interrupt an in-progress fade-in.
            if let rect = liveRect(of: macWindow) {
                let wasResize = dragMotion.isResize
                let oldDeadline = dragMotion.revealDeadline(since: lastDragActivityAt)
                let now = ContinuousClock.now
                guard dragMotion.record(rect, at: now) else { return }
                // When a slow drag speeds up, don't leave the timer sleeping through the new deadline.
                if dragSettleJob != nil, dragMotion.revealDeadline(since: now) < oldDeadline {
                    dragSettleJob?.cancel()
                    dragSettleJob = nil
                }
                if wasResize && !dragMotion.isResize && lastState == nil && isWindowOrdered {
                    // A grab near the top edge turned out to be a title-bar move. Cut the outgoing fade short.
                    hideMotionStroke()
                }
            }
            lastDragActivityAt = .now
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
        beginDragging(macWindow)
    }

    private func beginDragging(_ macWindow: MacWindow) {
        dragSettleJob?.cancel()
        dragSettleJob = nil
        lastDragActivityAt = .now
        let initialRect = (target === macWindow ? targetRect : nil) ?? macWindow.borderLayoutRect
        draggedTarget = macWindow
        dragMotion = BorderDragMotion(initialRect: initialRect, grabbedEdge: isResizeStart(for: macWindow, frame: initialRect))
        if let rect = liveRect(of: macWindow) { dragMotion.record(rect) }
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
        let wasEdgeResize = dragMotion.isResize
        draggedTarget = nil
        draggedTargetGeneration = nil
        dragMotion = BorderDragMotion()
        activeDrag = nil
        settledDuringDrag = false
        dragSettleJob?.cancel()
        dragSettleJob = nil
        clearNotifyMainOnNextDrag()

        // A tile can pause under the pointer before the real mouse-up triggers its snap. Keep its visible
        // border through that handoff, but don't confirm the free-drag frame as the result of the layout.
        if wasSettled, let current = target, current === previousDraggedTarget, lastState != nil {
            if let (focused, id) = focusedBorderTarget(config.focusedBorder), focused === current {
                if !current.isFloating && !wasEdgeResize {
                    pendingTiledSnap = PendingTiledSnap(current.windowId, startedAt: .now, waitForLayout: false)
                }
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
        // The drag-end pre-layout snaps a moved tile back into its slot. Don't flash its free-drag frame first.
        // An edge resize already updates the tiled layout live, so its border can fade back in right away.
        if !wasEdgeResize,
           let manipulatedId = currentlyManipulatedWithMouseWindowId,
           let focused = globalFocus.windowOrNil as? MacWindow,
           !focused.isFloating, focused.windowId == manipulatedId
        {
            pendingTiledSnap = PendingTiledSnap(focused.windowId, startedAt: now, waitForLayout: true)
            return
        }
        guard let (current, id) = focusedBorderTarget(config.focusedBorder),
              current === previousDraggedTarget || current.windowId == currentlyManipulatedWithMouseWindowId
        else {
            if lastState == nil && isWindowOrdered { withdraw(keepOrdered: false) }
            return
        }
        // For a short tiled move released before AX set `currentlyManipulatedWithMouseWindowId`, still guard against
        // confirming an unsnapped free-drag frame against a stale pre-drag `appliedAt`.
        if !current.isFloating && !wasEdgeResize {
            pendingTiledSnap = PendingTiledSnap(current.windowId, startedAt: now, waitForLayout: false)
        }
        current.borderVisibility.invalidate()
        update(current, nativeId: id, afterDrag: true)
    }

    func hideUnlessOwned(by pid: pid_t) {
        if let owner = target ?? draggedTarget, owner.app.pid != pid { hide(ifTarget: owner) }
    }

    /// A pop-up can be dismissed either before or after the incoming app gets its border.
    func willHideApp(_ pid: pid_t) {
        guard let owner = target ?? draggedTarget, owner.app.pid == pid else { return }
        owner.invalidateVisibility()
    }

    private func withdraw(keepOrdered: Bool, fadeBackIn: Bool = false) {
        confirmed = nil
        targetRect = nil
        let wasVisible = lastState != nil
        lastState = nil
        guard isWindowOrdered else { return }
        if !keepOrdered {
            orderOutWindow()
            return
        }
        // Refreshes can reach here repeatedly while waiting for the new frame. Keep the fade intact.
        if wasVisible && fadeBackIn {
            hideMotionStroke()
        } else if wasVisible {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            borderView.clear()
            window.alphaValue = 0
            CATransaction.commit()
            CATransaction.flush()
        }
        scheduleIdleOrderOutIfNeeded()
    }

    private func hideMotionStroke() {
        let isEdgeResize = draggedTarget != nil && dragMotion.isResize
        if !isEdgeResize { window.alphaValue = 0 }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderView.hideForDrag(isEdgeResize: isEdgeResize)
        CATransaction.commit()
        CATransaction.flush()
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
        borderView.clear()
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
        guard dragSettleJob == nil, let activeDrag, isThreeFingerDragEnabled() else { return }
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

    private func cancelDisappearanceCheck() {
        windowGoneJob?.cancel()
        windowGoneJob = nil
        tabReplacement = nil
    }

    func onWindowOrderEvent(_ event: WindowOrderEvent) {
        let observedIds = WindowOrderObserver.shared.observedIds
        switch event {
            case .shown(let id):
                if id == observedIds.first, windowGoneJob != nil || tabReplacement != nil {
                    // Reordered before the tab lookup replied. Its negative answer is now obsolete.
                    cancelDisappearanceCheck()
                    pendingTileRemoval = nil
                    if let target { verify(target, nativeId: id, immediately: true) }
                }
                if goneWindowId == id {
                    goneWindowId = nil
                    if id == observedIds.first { pendingTileRemoval = nil }
                    if TrayMenuModel.shared.isEnabled { scheduleCancellableCompleteRefreshSession(.ax("window shown again")) }
                }
                // The first read can beat the app's order-in. Wake that check without cutting short
                // a resize debounce or the wait for a closed tile to be removed from layout.
                if id == awaitingOrderIn, let target, target.cornerRestore == nil,
                   target.macApp.nativeWindowId(of: target.windowId) == id
                {
                    verify(target, nativeId: id, immediately: true)
                }
                if observedIds.contains(id), lastState == nil { updateFocusedWindowBorder() }
            case .frameChanged(let id):
                if let draggedTarget {
                    if draggedTarget.macApp.nativeWindowId(of: draggedTarget.windowId) == id { dragged(draggedTarget) }
                } else if let target, let snap = pendingTiledSnap, snap.windowId == target.windowId,
                          lastState?.belowNativeWindowId == id, ContinuousClock.now < snap.confirmUntil
                {
                    // The paused tile was visible before release. Verify as soon as it snaps, even if the
                    // first release check already ran and the app hasn't sent AXMoved yet.
                    verify(target, nativeId: id, immediately: true, afterDrag: true)
                } else if let activeDrag, activeDrag.generation == currentMousePressGeneration(),
                          let target, activeDrag.evaluatedTargetWindowId == target.windowId,
                          lastState?.belowNativeWindowId == id, let targetRect,
                          targetRect.contains(activeDrag.startPoint.asMyPoint),
                          !target.macApp.hasPendingFrameChange(target.windowId),
                          let rect = WindowOrderObserver.shared.currentRect(of: id), rect != targetRect
                {
                    // A custom drag region can be below the title bar. Don't wait for a late AXMoved to
                    // hide the old outline. Selecting text doesn't change the window frame.
                    dragged(target)
                } else if let target, id == (tabReplacement ?? observedIds.first), windowGoneJob == nil {
                    frameChangedOutsideDrag(target, id)
                }
            case .gone(let id):
                // A hidden window can be destroyed after focus moved. Only the window under the
                // stroke (including a replacement native tab) can withdraw the current border.
                if id == goneWindowId, id != observedIds.first { goneWindowId = nil }
                guard id == (tabReplacement ?? observedIds.first), let window = target ?? draggedTarget else { return }
                guard windowGoneJob == nil else { return }
                reorderJob?.cancel()
                reorderJob = nil
                // A focus change may cancel the lookup below. An old AX reply must then recheck this
                // window instead of immediately drawing it from its last known tiling slot.
                window.borderVisibility.invalidate()
                confirmedSizeCache = nil
                pendingTileRemoval = PendingTileRemoval(window)
                guard lastState != nil, let rect = targetRect else { return windowGone(window, id) }
                windowGoneJob = Task.startUnstructured { @MainActor in
                    // Switching native tabs swaps one window for another in the same place. The border must not blink
                    let replacement = await fetchWindowInSamePlace(rect, ownerPid: window.app.pid, except: id)
                    guard !Task.isCancelled else { return }
                    self.windowGoneJob = nil
                    guard self.target === window, self.targetRect == rect else { return }
                    guard let first = observedIds.first, let replacement else { return self.windowGone(window, id) }
                    self.followTab(replacement, replacing: first, of: window, at: rect)
                }
        }
    }

    private func followTab(_ id: CGWindowID, replacing original: CGWindowID, of window: MacWindow, at rect: Rect) {
        if id == original {
            cancelDisappearanceCheck()
            pendingTileRemoval = nil
            verify(window, nativeId: id, immediately: true)
            return
        }
        tabReplacement = id
        WindowOrderObserver.shared.observe([original, id])
        // It could have closed or moved between the list read and subscribing to it.
        reorderJob = Task.startUnstructured { @MainActor in
            defer { if !Task.isCancelled { self.reorderJob = nil } }
            let snapshot = await fetchWindowSnapshots([id], expected: rect)?[id]
            guard !Task.isCancelled, self.target === window, self.tabReplacement == id else { return }
            guard let snapshot, snapshot.rect == rect,
                  snapshot.placement(for: window.app.pid, on: globalUnsortedMonitorInfos.map(\.visibleRect)) == .visible
            else { return self.windowGone(window, id) }
            self.pendingTileRemoval = nil
        }
    }

    /// Apps can shrink or move a window during their close animation without a mouse drag.
    /// Don't leave the old outline up until order-out, or redraw it on each AX notification.
    private func frameChangedOutsideDrag(_ window: MacWindow, _ id: CGWindowID) {
        guard let previous = movingRect ?? targetRect else {
            if reorderJob != nil { signalMoveWake() }
            return
        }
        guard let rect = WindowOrderObserver.shared.currentRect(of: id),
              !RequestedFrame(topLeft: previous.topLeftCorner, size: previous.size).matches(rect) else { return }
        if tabReplacement != nil { return windowGone(window, id) }
        if movingRect == nil {
            window.borderVisibility.invalidate()
            confirmedSizeCache = nil
            withdraw(keepOrdered: true, fadeBackIn: true)
        }
        movingRect = rect
        verify(window, nativeId: id, immediately: true, notBefore: .now + .milliseconds(45))
    }

    private func liveRect(of window: MacWindow) -> Rect? {
        guard let nativeId = window.macApp.nativeWindowId(of: window.windowId), nativeId != kCGNullWindowID else { return nil }
        observeOrder(of: nativeId)
        return WindowOrderObserver.shared.currentRect(of: nativeId)
    }

    private func isResizeStart(for window: MacWindow, frame: Rect?) -> Bool {
        if activeDrag?.gestureWindowDrag == true { return false }
        if let grabbed = windowGrabbedByEdge() { return grabbed == window.macApp.nativeWindowId(of: window.windowId) }
        guard let activeDrag, let frame else { return false }
        return isResizeGrab(activeDrag.startPoint, frame: frame)
    }

    private func windowGone(_ window: MacWindow, _ nativeId: CGWindowID) {
        // Not destroyed for sure: it can come back. Until then, no sample confirms it
        if tabReplacement != nil { pendingTileRemoval = PendingTileRemoval(window) }
        goneWindowId = nativeId
        window.invalidateVisibility()
        Task.startUnstructured { @MainActor in
            // A minimized window goes away too, slightly before macOS tells that it's minimized. A refresh follows that,
            // and the hiding of an app, anyway
            try? await Task.sleep(for: .milliseconds(50))
            guard self.goneWindowId == nativeId, TrayMenuModel.shared.isEnabled,
                  window.borderVisibility == .unverified, !window.macApp.isAppHidden else { return }
            scheduleCancellableCompleteRefreshSession(.ax("window gone"))
        }
    }

    /// Resume the verification as soon as all the new tile frames have been requested, without waiting
    /// for the floating windows or other displays. The normal frame checks handle a slow resize or clamp.
    func didLayoutTiles(_ workspace: Workspace) {
        guard let removal = pendingTileRemoval, removal.resolved(by: workspace) else { return }
        pendingTileRemoval = nil
        guard let target, removal.holds(target), lastState == nil, target.cornerRestore == nil,
              let (current, id) = focusedBorderTarget(config.focusedBorder), current === target else { return }
        verify(target, nativeId: id, immediately: true)
    }

    func restored(_ window: MacWindow, rect: Rect) {
        guard target === window, let (current, id) = focusedBorderTarget(config.focusedBorder), current === window else { return }
        // A restore batch can have sampled this window before a subsequent move or resize.
        if let live = WindowOrderObserver.shared.currentRect(of: id), !ConfirmedBorderFrame.matchesObservation(rect, live: live) {
            window.borderVisibility.invalidate()
            withdraw(keepOrdered: true)
            verify(window, nativeId: id, immediately: true)
            return
        }
        confirmed = ConfirmedBorderFrame(id, layout: window.borderLayoutRect, rect: rect)
        confirmedSizeCache = (window.windowId, rect.size)
        show(around: rect, belowNativeWindowId: id, floating: window.isFloating)
        orderInvalidated = false
        verify(window, nativeId: id, immediately: false)
    }

    /// An AX move may arrive while a border check is sleeping or after the last restore check.
    /// Moves matching our own frame don't trigger a refresh.
    func movedWhileWaiting(_ window: MacWindow) {
        guard target === window, window.cornerRestore == nil, windowGoneJob == nil, tabReplacement == nil else { return }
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
        let changed = target !== window || confirmed.map { $0.nativeId != nativeId } == true
        if changed {
            // A replacement tab is already observed and verified in place. Every other change of
            // target loses continuity: a background window can have closed, moved or been parked.
            let tabRect = tabReplacement == nativeId && target?.app.pid == window.app.pid ? targetRect : nil
            if lastState == nil, isWindowOrdered, borderView.isFadingOutAnotherWindow(than: nativeId) { orderOutWindow() }
            cancelDisappearanceCheck()
            movingRect = nil
            reorderJob?.cancel()
            reorderJob = nil
            target = window
            focusChangedAt = afterDrag ? nil : .now
            commandResize = nil
            confirmed = tabRect.map { ConfirmedBorderFrame(nativeId, layout: window.borderLayoutRect, rect: $0) }
            if tabRect != nil { window.borderVisibility = .visible }
        } else if windowGoneJob != nil || tabReplacement != nil {
            return // The old window can still be AX-focused while it is already ordered out.
        }
        observeOrder(of: nativeId)
        // A returning workspace has one check for all its windows. Don't order against a predicted slot in the meantime.
        if let restore = window.cornerRestore {
            // A cancelled layout may have queued the frame and never reached the batch at the end of the session.
            if !restore.started { CornerRestore.verify([window]) }
            withdraw(keepOrdered: true)
            return
        }
        if changed, !afterDrag, let removal = pendingTileRemoval, removal.holds(window) {
            window.borderVisibility.invalidate()
            withdraw(keepOrdered: true)
            verify(window, nativeId: nativeId, immediately: true, notBefore: removal.deadline)
            return
        }
        let layout = window.borderLayoutRect
        // During a delayed drop, keep the confirmed outline until WindowServer commits the snap. A predicted
        // slot could be on the other side of the screen while the app still shows the window under the pointer.
        if let snap = pendingTiledSnap, snap.windowId == window.windowId, lastState?.belowNativeWindowId == nativeId,
           ContinuousClock.now < snap.confirmUntil, reorderJob != nil { return }
        if let confirmed, !confirmed.matches(nativeId, layout: layout) ||
            !window.macApp.canConfirmBorder(window.windowId, rect: confirmed.rect, sampledAt: .now)
        {
            self.confirmed = nil
        }
        let lostConfirmation = confirmed == nil && window.borderVisibility == .visible
        if lostConfirmation { window.borderVisibility.invalidate() }
        let needsSample = window.borderVisibility != .visible || confirmed == nil
        if !needsSample, let confirmed {
            // AXMainWindowChanged can arrive before AXUIElementDestroyed.
            if changed || !orderInvalidated { show(around: confirmed.rect, belowNativeWindowId: nativeId, floating: window.isFloating) }
        } else {
            withdraw(keepOrdered: true)
        }
        // Activation, unhide and AX focus events often land together. Don't cancel an in-flight first sample for
        // the same window: its first successful presentation always orders the border anyway.
        if changed || lostConfirmation || (orderInvalidated && lastState != nil) || (reorderJob == nil && (needsSample || orderInvalidated)) {
            verify(window, nativeId: nativeId, immediately: needsSample || orderInvalidated, afterDrag: afterDrag)
        } else if reorderJob == nil, let confirmed {
            verify(window, nativeId: nativeId, immediately: true, reorder: false, notBefore: confirmed.nextVisibilityCheck())
        }
        orderInvalidated = false
    }

    private func show(around rect: Rect, belowNativeWindowId: UInt32, floating: Bool, reorder: Bool = false) {
        guard let target else { return }
        movingRect = nil
        awaitingOrderIn = nil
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
        let needsReveal = lastState == nil || !isWindowOrdered || window.alphaValue < 1
        let state = FocusedBorderState(frame: frame, color: color, width: cfg.width, radius: cfg.radius,
                                       belowNativeWindowId: belowNativeWindowId, drawAbove: geometry.drawAbove)
        let changes = FocusedBorderChanges(from: needsReveal ? nil : lastState, to: state, orderInvalidated: reorder)
        if changes.isEmpty { return }
        idleOrderOutJob?.cancel()
        idleOrderOutJob = nil
        lastState = state
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if changes.contains(.style) {
            borderView.setStyle(color: color.nsColor.cgColor, width: width, radius: CGFloat(cfg.radius))
        }
        // The content view follows the size of the window, and its layer follows the size of the view
        if changes.contains(.frame) { window.setFrame(frame, display: false) }
        window.order(geometry.drawAbove ? .above : .below, relativeTo: Int(belowNativeWindowId))
        borderView.reveal(for: belowNativeWindowId)
        CATransaction.commit()
        if needsReveal && window.alphaValue < 1 {
            // Flush geometry/layer changes while alpha is 0 so an old frame can never flash before revealing.
            CATransaction.flush()
            window.alphaValue = 1
        }
        isWindowOrdered = true
        CATransaction.flush()
        // The shortcut can finish before the first WindowServer confirmation or workspace restore.
        if let start = focusChangedAt {
            focusChangedAt = nil
            let elapsed = ContinuousClock.now - start
            if elapsed >= .milliseconds(100) {
                eventLog("Slow focus border: \(Int(elapsed / .milliseconds(1))) ms until first presentation (floating: \(floating))")
            }
        }
    }

    private func scheduleDragSettle(for window: MacWindow, generation: UInt64) {
        dragSettleJob?.cancel()
        dragSettleJob = Task.startUnstructured { @MainActor in
            defer { if !Task.isCancelled { self.dragSettleJob = nil } }
            while !Task.isCancelled {
                guard let activeDrag = self.activeDrag,
                      activeDrag.generation == generation,
                      currentMousePressGeneration() == generation,
                      self.draggedTarget === window,
                      self.lastState == nil
                else { return }
                let lastInput = latestMouseDragTimestamp(forGeneration: generation)
                let lastActivity = maxInstant(self.lastDragActivityAt, lastInput)
                let deadline = self.dragMotion.revealDeadline(since: lastActivity)
                if ContinuousClock.now < deadline {
                    try? await Task.sleep(until: deadline, tolerance: .milliseconds(1), clock: .continuous)
                    continue
                }
                await self.restoreSettledDrag(window, generation: generation, quietSince: lastActivity)
                return
            }
        }
    }

    private func restoreSettledDrag(_ window: MacWindow, generation: UInt64, quietSince: ContinuousClock.Instant) async {
        guard let nativeId = window.macApp.nativeWindowId(of: window.windowId), nativeId != kCGNullWindowID else { return }
        let sampledAt = ContinuousClock.now
        let snapshots = await fetchWindowSnapshots([nativeId], expected: nil)
        guard !Task.isCancelled,
              let activeDrag,
              activeDrag.generation == generation,
              currentMousePressGeneration() == generation,
              draggedTarget === window,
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
              eligible === window, eligibleId == nativeId
        else { return }
        guard window.macApp.canConfirmBorder(window.windowId, rect: snapshot.rect, sampledAt: sampledAt) else {
            // The shorter quiet interval can land inside a frame's 100 ms commit grace period. Recheck once
            // that expires, without waiting for the trackpad's delayed release.
            if let applied = window.macApp.frameAppliedAt(window.windowId) {
                let deadline = applied + SettlingCheckSchedule.clampConfirmationDelay
                if deadline > sampledAt {
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    if !Task.isCancelled { scheduleDragSettle(for: window, generation: generation) }
                }
            }
            return
        }
        guard armNotifyMainOnNextDrag(forGeneration: generation, ifLastDragAtMost: quietSince) else {
            scheduleDragSettle(for: window, generation: generation)
            return
        }
        settledDuringDrag = true
        dragMotion.record(snapshot.rect)
        target = window
        confirmed = ConfirmedBorderFrame(nativeId, layout: window.borderLayoutRect, rect: snapshot.rect)
        confirmedSizeCache = (window.windowId, snapshot.rect.size)
        window.borderVisibility = .visible
        show(around: snapshot.rect, belowNativeWindowId: nativeId, floating: window.isFloating, reorder: true)
    }

    /// Some apps raise themselves well after activation. Keep the retries tied to the target, not to a particular
    /// frame or style. A hide or target change cancels the job, including a WindowServer reply already in flight.
    private func verify(
        _ window: MacWindow,
        nativeId: CGWindowID,
        immediately: Bool,
        reorder: Bool = true,
        afterDrag: Bool = false,
        notBefore start: ContinuousClock.Instant = .now,
    ) {
        reorderJob?.cancel()
        awaitingOrderIn = nil
        let isAfterDrag = afterDrag || draggedTarget === window
        reorderJob = Task.startUnstructured { @MainActor in
            defer { if !Task.isCancelled { self.reorderJob = nil } }
            if start > .now {
                try? await Task.sleep(until: start, tolerance: .milliseconds(1), clock: .continuous)
                if Task.isCancelled { return }
            }
            let times = reorder ? borderCheckTimes(immediately: immediately, floating: window.isFloating) : [.zero]
            var result = BorderCheck.complete
            for delay in times {
                // Don't replay missed deadlines if a WindowServer read took longer than a frame.
                if !shouldCheckBorder(at: delay, elapsed: start.duration(to: .now), hasBorder: self.lastState != nil) { continue }
                if delay != .zero { try? await Task.sleep(until: start + delay, clock: .continuous) }
                if Task.isCancelled { return }
                result = await self.check(window, nativeId: nativeId, reorder: reorder, afterDrag: isAfterDrag)
                if Task.isCancelled { return }
                if delay == .zero, result == .settling, self.lastState == nil {
                    result = await self.settlePendingFrame(window, nativeId: nativeId, reorder: reorder, afterDrag: isAfterDrag)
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
                result = await self.check(window, nativeId: nativeId, reorder: reorder)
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
        // A clamped tile can still use the single-window read. A mismatch always falls back to
        // checking the whole desktop, and the live reply still has to pass every check below.
        let expected: Rect?
        if checkingOverview {
            expected = nil
        } else if let known = commandResize?.pendingFrame ?? targetRect {
            expected = known
        } else if window.isFloating {
            expected = afterDrag ? nil : layout
        } else if let layout, !afterDrag, pendingTiledSnap?.windowId != window.windowId {
            expected = window.macApp.settledTileRect(window.windowId, for: layout) ?? layout
        } else {
            expected = layout
        }
        let generation = moveWakeGeneration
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
        checkingOverview = snapshots == nil
        guard let snapshots else {
            window.borderVisibility.invalidate()
            withdraw(keepOrdered: false)
            return .overview
        }
        guard lastState?.frame == frame else { return .settling }
        guard let snapshot = snapshots[nativeId], snapshot.placement(for: window.app.pid, on: globalUnsortedMonitorInfos.map(\.visibleRect)) == .visible else {
            awaitingOrderIn = nativeId
            window.borderVisibility.invalidate()
            withdraw(keepOrdered: false)
            return .complete
        }
        if matchesActiveDrag(for: window, liveRect: snapshot.rect) {
            dragged(window)
            return .complete
        }
        if let commandResize, !commandResize.canConfirm(snapshot.rect) { return .settling }
        // If a frame notification arrived during the read, the reply can already be out of date.
        if generation != moveWakeGeneration,
           !ConfirmedBorderFrame.matchesObservation(snapshot.rect, live: WindowOrderObserver.shared.currentRect(of: nativeId))
        {
            return .settling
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
        confirmed = ConfirmedBorderFrame(nativeId, layout: latest, rect: snapshot.rect)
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

/// The target keeps its last command to distinguish a single press from a burst of repeats. While the app
/// is reporting its minimum size, only an exact match can be revealed without waiting for recentering.
@MainActor final class FloatingResizeRequest {
    private let startedAt: ContinuousClock.Instant
    let revealAt: ContinuousClock.Instant
    private(set) var pendingFrame: Rect?
    var preferObservation = false

    init(_ requested: Rect, previous: FloatingResizeRequest?, now: ContinuousClock.Instant = .now) {
        startedAt = now
        pendingFrame = requested
        // Leave room for the next press at the current pace, but keep a single step responsive.
        if let spacing = previous.map({ now - $0.startedAt }), spacing < .milliseconds(200) {
            revealAt = now + min(.milliseconds(160), spacing + .milliseconds(35))
            preferObservation = previous?.preferObservation == true
        } else {
            revealAt = now + .milliseconds(40)
        }
    }

    func canConfirm(_ rect: Rect) -> Bool { pendingFrame == nil || pendingFrame == rect }

    func finish() { pendingFrame = nil }
}

/// The grab point predicts a resize only until the first real change. A title bar can overlap the edge.
struct BorderDragMotion {
    private var rect: Rect?
    private var resized: Bool?
    private var lastStepAt: ContinuousClock.Instant?
    private var lastSpacing: Duration?
    private var fineMoveUntil: ContinuousClock.Instant?
    var grabbedEdge: Bool

    init(initialRect: Rect? = nil, grabbedEdge: Bool = false) {
        rect = initialRect
        self.grabbedEdge = grabbedEdge
    }

    var isResize: Bool { resized ?? grabbedEdge }

    /// Only used while Three-Finger Drag is holding the button down. Mouse-up bypasses the debounce.
    func revealDeadline(since lastActivity: ContinuousClock.Instant) -> ContinuousClock.Instant {
        if isResize { return lastActivity + .milliseconds(45) }
        guard lastStepAt != nil else { return lastActivity + .milliseconds(120) }
        return max(lastActivity + .milliseconds(28), fineMoveUntil ?? lastActivity)
    }

    @discardableResult mutating func record(_ next: Rect, at now: ContinuousClock.Instant = .now) -> Bool {
        guard rect != next else { return false }
        if let rect, resized != true { resized = rect.size != next.size }
        let spacing = lastStepAt.map { now - $0 }
        if let rect, !isResize {
            let distance = max(abs(next.minX - rect.minX), abs(next.minY - rect.minY))
            // Fine adjustments arrive as single points or several coalesced into one report. Keep a slow
            // drag hidden through a burst of closely spaced steps, but let a fast move reset the deadline.
            let fine = if let spacing {
                distance <= 1 || spacing >= .milliseconds(10) * Double(distance)
            } else {
                distance <= 2 // No previous step to estimate speed yet.
            }
            fineMoveUntil = fine ? max(fineMoveUntil ?? now, now + fineMoveDelay(spacing: spacing)) : nil
        }
        lastSpacing = spacing
        lastStepAt = now
        rect = next
        return true
    }

    private func fineMoveDelay(spacing: Duration?) -> Duration {
        guard let spacing else { return .milliseconds(120) }
        if spacing < .milliseconds(20) { return .milliseconds(45) }
        // Allow two steps at the current pace, with extra room if the gaps are growing. Bound the wait
        // well below macOS's ~660 ms delayed release even after a long pause.
        let increase = max(.zero, spacing - (lastSpacing ?? spacing))
        return min(.milliseconds(360), max(.milliseconds(120), spacing * 2 + increase * 3))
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

/// Whether macOS resizes the window by a drag from `point`, rather than moves it.
func isResizeGrab(_ point: CGPoint, frame: Rect) -> Bool {
    let (inside, outside): (CGFloat, CGFloat) = (5, 12)
    guard point.x >= frame.minX - outside, point.x <= frame.maxX + outside,
          point.y >= frame.minY - outside, point.y <= frame.maxY + outside else { return false }
    return point.x <= frame.minX + inside || point.x >= frame.maxX - inside ||
        point.y <= frame.minY + inside || point.y >= frame.maxY - inside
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
final class BorderView: NSView {
    // AppKit owns the backing layer. Keep the stroke's animation independent of view layout and window ordering.
    let stroke = CALayer()
    private var owner: CGWindowID?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        stroke.frame = bounds
        stroke.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(stroke)
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {}

    func isFadingOutAnotherWindow(than id: CGWindowID) -> Bool {
        owner != nil && owner != id && stroke.opacity == 0 && stroke.animation(forKey: "opacity") != nil
    }

    /// A moving window would leave a fading outline behind. Keep ownership so the same window still fades
    /// in at its destination, including when the user resumes a move partway through that fade.
    func hideForDrag(isEdgeResize: Bool) {
        if isEdgeResize {
            animateOpacity(to: 0, duration: 0.12)
        } else {
            stroke.removeAnimation(forKey: "opacity")
            stroke.opacity = 0
        }
    }

    func reveal(for id: CGWindowID) {
        if owner == id {
            // The delayed order checks and frame corrections must let the animation finish.
            if stroke.opacity == 0 { animateOpacity(to: 1, duration: 0.16) }
        } else {
            owner = id
            stroke.removeAnimation(forKey: "opacity")
            stroke.opacity = 1
        }
    }

    func clear() {
        owner = nil
        stroke.removeAnimation(forKey: "opacity")
        stroke.opacity = 0
    }

    private func animateOpacity(to end: Float, duration: CFTimeInterval) {
        let start = stroke.animation(forKey: "opacity") == nil ? stroke.opacity : stroke.presentation()?.opacity ?? stroke.opacity
        stroke.opacity = end
        guard start != end else {
            stroke.removeAnimation(forKey: "opacity")
            return
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = start
        fade.toValue = end
        fade.duration = duration * Double(abs(end - start))
        fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.28, 0.22, 0.42, 1)
        stroke.add(fade, forKey: "opacity")
    }

    /// The same as stroking the rounded rect that is inset by half of `width` with `radius + width / 2`: the outer edge is
    /// the bounds with `radius + width`, and the inner edge is inset by `width` with `radius`. The layer draws its border
    /// inside the bounds
    func setStyle(color: CGColor, width: CGFloat, radius: CGFloat) {
        stroke.borderColor = color
        stroke.borderWidth = width
        stroke.cornerRadius = radius + width
        stroke.cornerCurve = .circular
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
