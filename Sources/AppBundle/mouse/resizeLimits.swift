import AppKit
import Common
import os

/// Fork: a tiled window dragged bigger stops where the windows on the other side of the edge reach their minimum size,
/// just as it stops at its own minimum when it's dragged smaller. macOS has no maximum size that one app can set on the
/// window of another, so while the user drags a window's edge, the mouse events that the app gets are kept within the
/// limit: the edge and the cursor stop there.
///
/// The limit is set as soon as the mouse goes down on a tile's edge, from the layout. Some apps, e.g. Microsoft Teams,
/// tell about their resize so late that the edge would be far beyond the limit by then

/// Where the edges of a tiled window can go, so that the windows beyond each edge keep their minimum size
struct EdgeLimits: Equatable, Sendable {
    var left: CGFloat
    var right: CGFloat
    var top: CGFloat
    var bottom: CGFloat
}

extension Window {
    @MainActor func edgeLimits(innerGaps: ResolvedGaps.Inner) -> EdgeLimits? {
        guard let area = nodeWorkspace?.rootTilingContainer.lastAppliedLayoutPhysicalRect else { return nil }
        func limit(_ direction: CardinalDirection) -> CGFloat {
            let gap = CGFloat(innerGaps.get(direction.orientation))
            var space: CGFloat = 0
            var rect = area
            if let (parent, ownIndex, _) = closestParent(hasInhabitedChildrenInDirection: direction, withLayout: .tiles),
               let parentRect = parent.lastAppliedLayoutPhysicalRect
            {
                let beyond = direction.isPositive ? parent.children.dropFirst(ownIndex + 1) : parent.children.prefix(ownIndex)
                let windows = beyond.filter { $0.tilingTreeNodeCasesOrDie().isInhabited }
                space = windows.reduce(0) { $0 + $1.minimumSize(direction.orientation, innerGap: gap) + gap }
                rect = parentRect
            }
            return switch direction {
                case .left: rect.minX + space
                case .right: rect.maxX - space
                case .up: rect.minY + space
                case .down: rect.maxY - space
            }
        }
        return EdgeLimits(left: limit(.left), right: limit(.right), top: limit(.up), bottom: limit(.down))
    }
}

/// Where the cursor can go while it drags a window's edges
struct CursorClamp: Equatable, Sendable {
    var minX: CGFloat = -.infinity
    var maxX: CGFloat = .infinity
    var minY: CGFloat = -.infinity
    var maxY: CGFloat = .infinity

    func apply(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, minX), maxX), y: min(max(point.y, minY), maxY))
    }
}

/// The cursor's bound for an edge at `edge` grabbed at `grab`: the app moves the edge as far as the cursor moves
private func cursorBound(limit: CGFloat, edge: CGFloat, grab: CGFloat, isMax: Bool) -> CGFloat {
    // A window that is already beyond its limit, e.g. when there isn't room for every minimum, isn't made smaller
    (isMax ? max(limit, edge) : min(limit, edge)) + grab - edge
}

/// A tile on the screen, for the event tap
struct ResizableTile: Sendable {
    let windowNumber: CGWindowID
    let rect: Rect
    let limits: EdgeLimits
}

/// The edge of a tile that a drag grabs
struct EdgeGrab: Equatable, Sendable {
    let windowNumber: CGWindowID
    let clamp: CursorClamp
}

/// The tile edge that a drag starting at `point` grabs, if any. `windowUnderPoint` gives the topmost window at the point:
/// nil if there's none, as in the gaps between tiles. It's asked only near an edge
func grabbedEdge(at point: CGPoint, tiles: [ResizableTile], windowUnderPoint: () -> CGWindowID?) -> EdgeGrab? {
    // How far inside and outside a window macOS lets the user grab its edge. Farther inside, the click is the app's
    let (inside, outside): (CGFloat, CGFloat) = (3, 12)
    var topmost: CGWindowID?? = nil
    for tile in tiles {
        let rect = tile.rect
        guard point.x > rect.minX - outside, point.x < rect.maxX + outside,
              point.y > rect.minY - outside, point.y < rect.maxY + outside else { continue }
        var clamp = CursorClamp()
        if point.x > rect.maxX - inside {
            clamp.maxX = cursorBound(limit: tile.limits.right, edge: rect.maxX, grab: point.x, isMax: true)
        } else if point.x < rect.minX + inside {
            clamp.minX = cursorBound(limit: tile.limits.left, edge: rect.minX, grab: point.x, isMax: false)
        }
        if point.y > rect.maxY - inside {
            clamp.maxY = cursorBound(limit: tile.limits.bottom, edge: rect.maxY, grab: point.y, isMax: true)
        } else if point.y < rect.minY + inside {
            clamp.minY = cursorBound(limit: tile.limits.top, edge: rect.minY, grab: point.y, isMax: false)
        }
        if clamp == CursorClamp() { continue }
        // The edge gets the click unless another window is on top of it
        let window = topmost ?? windowUnderPoint()
        topmost = window
        let isInside = point.x >= rect.minX && point.x <= rect.maxX && point.y >= rect.minY && point.y <= rect.maxY
        if isInside ? window == tile.windowNumber : window == nil { return EdgeGrab(windowNumber: tile.windowNumber, clamp: clamp) }
    }
    return nil
}

/// The app resized the window from `start` to `current` while the user drags it from `mouseDown`. On each axis, the
/// edge that moved while the opposite one stayed is the one being dragged
func updatedClamp(_ clamp: CursorClamp, limits: EdgeLimits, start: Rect, current: Rect, mouseDown: CGPoint) -> CursorClamp {
    func moved(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) >= 1 }
    var result = clamp
    switch (moved(start.minX, current.minX), moved(start.maxX, current.maxX)) {
        case (false, true):
            result.minX = -.infinity
            result.maxX = cursorBound(limit: limits.right, edge: start.maxX, grab: mouseDown.x, isMax: true)
        case (true, false):
            result.maxX = .infinity
            result.minX = cursorBound(limit: limits.left, edge: start.minX, grab: mouseDown.x, isMax: false)
        case (true, true): // Moved, not resized
            result.minX = -.infinity
            result.maxX = .infinity
        case (false, false):
            break
    }
    switch (moved(start.minY, current.minY), moved(start.maxY, current.maxY)) {
        case (false, true):
            result.minY = -.infinity
            result.maxY = cursorBound(limit: limits.bottom, edge: start.maxY, grab: mouseDown.y, isMax: true)
        case (true, false):
            result.maxY = .infinity
            result.minY = cursorBound(limit: limits.top, edge: start.minY, grab: mouseDown.y, isMax: false)
        case (true, true):
            result.minY = -.infinity
            result.maxY = .infinity
        case (false, false):
            break
    }
    return result
}

// MARK: - Event tap

/// Authoritative button transition seen at `.headInsertEventTap`, before AppKit updates `NSEvent.pressedMouseButtons`.
/// Bounded in age so an exotic OS state that swallows a mouse-up cannot pin `isLeftMouseButtonDown` forever.
struct TapMouseButtonState: Sendable, Equatable {
    static let overrideWindow: Duration = .milliseconds(250)

    var isDown: Bool? = nil
    var changedAt: ContinuousClock.Instant? = nil

    func isLeftButtonDown(now: ContinuousClock.Instant, systemPressedMouseButtons: () -> Int) -> Bool {
        if let isDown, let changedAt, changedAt.duration(to: now) < Self.overrideWindow {
            return isDown
        }
        return systemPressedMouseButtons() == 1
    }
}

/// First pointer movement of a left-button gesture, captured on the event tap before AppKit delivers it.
struct MouseDragGesture: Sendable, Equatable {
    let generation: UInt64
    let startPoint: CGPoint
    /// `Cmd+Ctrl` held while starting the drag (for macOS's `NSWindowShouldDragOnGesture`).
    let hasWindowDragModifiers: Bool
    /// macOS's Three-Finger Drag emits `.leftMouseDown` and `.leftMouseDragged` back-to-back (~8–20 µs apart).
    let isLikelyThreeFingerDrag: Bool
}

private struct MouseDragState: Sendable {
    var tiles: [ResizableTile] = []
    /// Windows that AeroSpace manages, tiled or not
    var knownWindows: Set<CGWindowID> = []
    var pressGeneration: UInt64 = 0
    var buttonState = TapMouseButtonState()
    var mouseDown: CGPoint? = nil
    var mouseDownTimestampNs: UInt64 = 0
    var mouseDownFlags: CGEventFlags = []
    var sentDragStart = false
    var activeDragGeneration: UInt64? = nil
    var lastDragAt: ContinuousClock.Instant? = nil
    /// Armed only after a floating three-finger drag settled quietly, so the first resumed drag re-hides immediately.
    var notifyMainOnNextDrag = false
    var clamp: CursorClamp? = nil
    /// The tile whose edge the mouse went down on
    var grabbedWindow: CGWindowID? = nil
}

/// Shared with the event tap's thread
private let mouseDragState = OSAllocatedUnfairLock(initialState: MouseDragState())
/// Only used on the event tap's thread once it's created
nonisolated(unsafe) private var resizeLimitTap: CFMachPort? = nil

/// The tap runs on its own thread, so that the mouse never waits for AeroSpace's main thread
func startResizeLimitTap() {
    if isUnitTest { return }
    let thread = Thread {
        let events: [CGEventType] = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        let mask = events.reduce(CGEventMask(0)) { $0 | CGEventMask(1 << $1.rawValue) }
        guard let tap = unsafe CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: resizeLimitTapCallback,
            userInfo: nil,
        ) else { return }
        unsafe resizeLimitTap = tap
        CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        CFRunLoopRun()
    }
    thread.name = "AeroSpace resize limits"
    thread.qualityOfService = .userInteractive
    thread.start()
}

private func resizeLimitTapCallback(_: CGEventTapProxy, type: CGEventType, event: CGEvent, _: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    switch type {
        case .leftMouseDown:
            let location = event.location
            let timestamp = event.timestamp
            let flags = event.flags
            let now = ContinuousClock.now
            let (tiles, knownWindows) = mouseDragState.withLock { ($0.tiles, $0.knownWindows) }
            let grab = grabbedEdge(at: location, tiles: tiles) { topmostWindow(at: location, knownWindows: knownWindows) }
            mouseDragState.withLock {
                $0.pressGeneration &+= 1
                $0.buttonState = TapMouseButtonState(isDown: true, changedAt: now)
                $0.mouseDown = location
                $0.mouseDownTimestampNs = timestamp
                $0.mouseDownFlags = flags
                $0.sentDragStart = false
                $0.activeDragGeneration = nil
                $0.lastDragAt = nil
                $0.notifyMainOnNextDrag = false
                $0.clamp = grab?.clamp
                $0.grabbedWindow = grab?.windowNumber
            }
        case .leftMouseDragged:
            let timestamp = event.timestamp
            let flags = event.flags
            let now = ContinuousClock.now
            let (clamp, startedGesture, resumedGeneration): (CursorClamp?, MouseDragGesture?, UInt64?) = mouseDragState.withLock { state in
                state.lastDragAt = now
                if !state.sentDragStart, let start = state.mouseDown {
                    state.sentDragStart = true
                    state.activeDragGeneration = state.pressGeneration
                    let deltaNs = timestamp >= state.mouseDownTimestampNs ? timestamp - state.mouseDownTimestampNs : 0
                    let combinedFlags = state.mouseDownFlags.union(flags)
                    let gesture = MouseDragGesture(
                        generation: state.pressGeneration,
                        startPoint: start,
                        hasWindowDragModifiers: combinedFlags.contains([.maskCommand, .maskControl]),
                        isLikelyThreeFingerDrag: deltaNs <= DragSettlePolicy.maxThreeFingerFirstDragDeltaNs,
                    )
                    return (state.clamp, gesture, nil)
                }
                if state.notifyMainOnNextDrag {
                    state.notifyMainOnNextDrag = false
                    return (state.clamp, nil, state.pressGeneration)
                }
                return (state.clamp, nil, nil)
            }
            if let clamp { event.location = clamp.apply(event.location) }
            // AXMoved can arrive well after WindowServer starts the drag. Send just the first event, never wait for
            // AppKit or query a window on the input thread. Guard by pressGeneration instead of NSEvent.pressedMouseButtons
            // because `.headInsertEventTap` runs before AppKit publishes the button press (especially in 8–16 µs 3-finger drags).
            if let startedGesture {
                DispatchQueue.main.async {
                    guard currentMousePressGeneration() == startedGesture.generation else { return }
                    FocusedWindowBorder.shared.dragBegan(startedGesture)
                }
            } else if let resumedGeneration {
                DispatchQueue.main.async {
                    guard currentMousePressGeneration() == resumedGeneration else { return }
                    FocusedWindowBorder.shared.dragResumed(generation: resumedGeneration)
                }
            }
        case .leftMouseUp:
            let now = ContinuousClock.now
            let (wasDrag, upGeneration) = mouseDragState.withLock { state -> (Bool, UInt64) in
                state.pressGeneration &+= 1
                state.buttonState = TapMouseButtonState(isDown: false, changedAt: now)
                state.mouseDown = nil
                state.mouseDownTimestampNs = 0
                state.mouseDownFlags = []
                state.clamp = nil
                state.grabbedWindow = nil
                state.lastDragAt = nil
                state.notifyMainOnNextDrag = false
                let wasDrag = state.sentDragStart
                state.sentDragStart = false
                state.activeDragGeneration = nil
                return (wasDrag, state.pressGeneration)
            }
            // The global AppKit mouse-up monitor can be 20–37 ms behind the tap. Restore immediately without waiting
            // for `NSEvent.pressedMouseButtons` to flip to 0.
            if wasDrag {
                DispatchQueue.main.async {
                    guard currentMousePressGeneration() == upGeneration else { return }
                    FocusedWindowBorder.shared.dragEnded(upGeneration: upGeneration)
                }
            }
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            mouseDragState.withLock {
                $0.buttonState = TapMouseButtonState()
                $0.notifyMainOnNextDrag = false
            }
            if let tap = unsafe resizeLimitTap { CGEvent.tapEnable(tap: tap, enable: true) }
        default:
            break
    }
    return unsafe Unmanaged.passUnretained(event)
}

func isTapLeftMouseButtonDown(
    now: ContinuousClock.Instant = .now,
    systemPressedMouseButtons: @autoclosure () -> Int = NSEvent.pressedMouseButtons,
) -> Bool {
    let buttonState = mouseDragState.withLock { $0.buttonState }
    return buttonState.isLeftButtonDown(now: now, systemPressedMouseButtons: systemPressedMouseButtons)
}

func currentMousePressGeneration() -> UInt64 {
    mouseDragState.withLock { $0.pressGeneration }
}

func latestMouseDragTimestamp(forGeneration generation: UInt64) -> ContinuousClock.Instant? {
    mouseDragState.withLock { state in
        state.pressGeneration == generation && state.activeDragGeneration == generation ? state.lastDragAt : nil
    }
}

func armNotifyMainOnNextDrag(forGeneration generation: UInt64, ifLastDragAtMost quietSince: ContinuousClock.Instant) -> Bool {
    mouseDragState.withLock { state in
        guard state.pressGeneration == generation, state.activeDragGeneration == generation else { return false }
        if let lastDragAt = state.lastDragAt, lastDragAt > quietSince { return false }
        state.notifyMainOnNextDrag = true
        return true
    }
}

func clearNotifyMainOnNextDrag() {
    mouseDragState.withLock { $0.notifyMainOnNextDrag = false }
}

/// The window that gets a click at the point. 0 for a window above the normal ones, e.g. a menu or a notification
private func topmostWindow(at point: CGPoint, knownWindows: Set<CGWindowID>) -> CGWindowID? {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    let ownPid = ProcessInfo.processInfo.processIdentifier
    for info in list { // From front to back
        guard let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
              let x = bounds["X"], let y = bounds["Y"], let width = bounds["Width"], let height = bounds["Height"],
              point.x >= x, point.x <= x + width, point.y >= y, point.y <= y + height,
              info[kCGWindowOwnerPID as String] as? pid_t != ownPid // The focused window's border lets clicks through
        else { continue }
        let number = info[kCGWindowNumber as String] as? CGWindowID ?? 0
        if info[kCGWindowLayer as String] as? Int ?? 0 != 0 {
            if info[kCGWindowAlpha as String] as? CGFloat ?? 1 > 0 { return 0 }
        } else if knownWindows.contains(number) {
            return number
        }
        // Other windows of the normal level that AeroSpace doesn't manage are usually overlays that let clicks through
    }
    return nil
}

/// Called after every layout
@MainActor
func publishResizableTiles() {
    var tiles: [ResizableTile] = []
    if TrayMenuModel.shared.isEnabled && !isUnitTest {
        for workspace in globalUnsortedMonitorInfos.map(\.visibleWorkspace) {
            let gaps = ResolvedGaps(gaps: config.gaps, monitor: workspace.workspaceMonitorInfo).inner
            for window in workspace.rootTilingContainer.allLeafWindowsRecursive {
                guard let window = window as? MacWindow, window.lifeStatus == .alive, !window.isFullscreen,
                      let rect = window.lastAppliedLayoutPhysicalRect,
                      let number = window.macApp.nativeWindowId(of: window.windowId),
                      let limits = window.edgeLimits(innerGaps: gaps) else { continue }
                tiles.append(ResizableTile(windowNumber: number, rect: rect, limits: limits))
            }
        }
    }
    let knownWindows = Set(MacWindow.allWindows.compactMap { $0.macApp.nativeWindowId(of: $0.windowId) })
    mouseDragState.withLock { [tiles] in
        $0.tiles = tiles
        $0.knownWindows = knownWindows
    }
}

/// The app resized the tiled window that the user drags. It had `start` as its rect and has `current` now
@MainActor
func limitResizeWithMouse(_ window: Window, start: Rect, current: Rect) {
    guard let mouseDown = mouseDragState.withLock({ $0.mouseDown }),
          let monitor = window.nodeWorkspace?.workspaceMonitorInfo,
          let limits = window.edgeLimits(innerGaps: ResolvedGaps(gaps: config.gaps, monitor: monitor).inner) else { return }
    mouseDragState.withLock {
        $0.clamp = updatedClamp($0.clamp ?? CursorClamp(), limits: limits, start: start, current: current, mouseDown: mouseDown)
    }
}

/// The tile whose edge the mouse button is down on. macOS lets the user drag the edge of a window that isn't focused
func windowGrabbedByEdge() -> CGWindowID? {
    mouseDragState.withLock { $0.grabbedWindow }
}

func stopLimitingResizeWithMouse() {
    mouseDragState.withLock { $0.clamp = nil }
}
