import AppKit
import Common

/// The window's frame as the window server has it. Unlike the frame from accessibility, it doesn't need an answer from the
/// app, which can be busy for a long time, e.g. while the user resizes its window. The coordinates are the same
func windowServerRect(_ windowId: CGWindowID) -> Rect? {
    windowServerRects([windowId])[windowId]
}

/// Same as ``windowServerRect``, for many windows at the cost of one request. Windows that the window server doesn't know
/// are left out
func windowServerRects(_ windowIds: [CGWindowID]) -> [CGWindowID: Rect] {
    guard let infos = windowDescriptions(windowIds) else { return [:] }
    var result: [CGWindowID: Rect] = [:]
    for info in infos {
        guard let windowId = info[kCGWindowNumber as String] as? CGWindowID,
              let rect = windowBounds(info)
        else { continue }
        result[windowId] = rect
    }
    return result
}

private func windowDescriptions(_ windowIds: [CGWindowID]) -> [[String: Any]]? {
    if windowIds.isEmpty { return [] }
    // The array holds the ids themselves, not NSNumbers
    var ids: [UnsafeRawPointer?] = unsafe windowIds.map { unsafe UnsafeRawPointer(bitPattern: UInt($0)) }
    guard let array = unsafe CFArrayCreate(nil, &ids, ids.count, nil) else { return nil }
    return CGWindowListCreateDescriptionFromArray(array) as? [[String: Any]]
}

private func windowBounds(_ info: [String: Any]) -> Rect? {
    guard let bounds = info[kCGWindowBounds as String] as? NSDictionary,
          let rect = CGRect(dictionaryRepresentation: bounds) else { return nil }
    return Rect(topLeftX: rect.minX, topLeftY: rect.minY, width: rect.width, height: rect.height)
}

struct WindowServerSnapshot: Sendable {
    let pid: pid_t
    let rect: Rect
    let isOnScreen: Bool
    let alpha: Double

    enum Placement { case visible, offscreen, unavailable }

    func placement(for owner: pid_t, on displays: [Rect]) -> Placement {
        guard pid == owner, isOnScreen, alpha > 0, rect.width > 1, rect.height > 1, !displays.isEmpty else { return .unavailable }
        return displays.contains(where: rect.isVisible) ? .visible : .offscreen
    }
}

extension Rect {
    // hideInCorner leaves a point inside the usable display. macOS can also push the title bar up by several dozen
    // points, so neither kCGWindowIsOnscreen nor a nonempty intersection is enough. Allow genuinely small windows.
    func isVisible(on display: Rect) -> Bool {
        min(maxX, display.maxX) - max(minX, display.minX) >= min(16, width) &&
            min(maxY, display.maxY) - max(minY, display.minY) >= min(16, height)
    }
}

// Border work must never queue ahead of a session waiting for frame checks.
private let visibilityQueue = DispatchQueue(label: "Aeroman.windowVisibility", qos: .userInteractive)
// A slow scan for a replacement tab mustn't delay verification of the next focused window.
private let tabLookupQueue = DispatchQueue(label: "Aeroman.tabLookup", qos: .userInteractive)

/// A nil batch means the desktop is temporarily scaled, not that any window disappeared. For geometry we
/// don't already know, read the Dock cover and windows in *one* WindowServer list so they describe the same
/// instant. The common case (a window in its expected slot) still only asks for that window.
@MainActor func fetchWindowSnapshots(_ ids: [CGWindowID], expected: Rect? = nil) async -> [CGWindowID: WindowServerSnapshot]? {
    if ids.isEmpty || Task.isCancelled { return [:] }
    // Use the same cached display configuration as the layout. Don't ask CoreGraphics about each screen again.
    let displays = globalUnsortedMonitorInfos.map { CGRect(x: $0.rect.minX, y: $0.rect.minY, width: $0.width, height: $0.height) }
    return await readWindowSnapshots(ids, expected: expected, displays: displays)
}

/// During a burst of focus changes the serial queue can still contain checks for previous windows.
/// Skip those before making any calls, and check again before escalating to a full desktop scan.
@MainActor func readWindowSnapshots(
    _ ids: [CGWindowID], expected: Rect?, displays: [CGRect],
    describe: @escaping @Sendable ([CGWindowID]) -> WindowServerSnapshot? = { ids in
        guard let info = windowDescriptions(ids)?.first, info[kCGWindowNumber as String] as? CGWindowID == ids.first else { return nil }
        return WindowServerSnapshot(info)
    },
    desktop: @escaping @Sendable () -> [[String: Any]] = {
        CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
    },
) async -> [CGWindowID: WindowServerSnapshot]? {
    typealias Reply = (windows: [CGWindowID: WindowServerSnapshot]?, started: ContinuousClock.Instant, finished: ContinuousClock.Instant, scanned: Bool)
    let queued = ContinuousClock.now
    let reply = JobContinuation<Reply>()
    let result: Reply? = try? await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            guard reply.set(continuation) else { return }
            visibilityQueue.async {
                guard reply.isAwaitingResult else { return }
                let started = ContinuousClock.now
                if ids.count == 1, let expected, let snapshot = describe(ids), snapshot.rect == expected, snapshot.isOnScreen {
                    reply.resume(returning: ([ids[0]: snapshot], started, .now, false))
                    return
                }
                guard reply.isAwaitingResult else { return }
                let infos = desktop()
                guard !hasMissionControlCover(in: infos, displayBounds: displays) else {
                    reply.resume(returning: (nil, started, .now, true))
                    return
                }
                var windows: [CGWindowID: WindowServerSnapshot] = [:]
                let wanted = Set(ids)
                for info in infos {
                    guard let id = info[kCGWindowNumber as String] as? CGWindowID, wanted.contains(id) else { continue }
                    windows[id] = WindowServerSnapshot(info)
                }
                reply.resume(returning: (windows, started, .now, true))
            }
        }
    } onCancel: {
        reply.cancel()
    }
    guard let result, !Task.isCancelled else { return [:] }
    let resumed = ContinuousClock.now
    if resumed - queued >= .milliseconds(32) {
        func ms(_ d: Duration) -> Int { Int(d / .milliseconds(1)) }
        eventLog("Slow border snapshot: \(ms(resumed - queued)) ms (queue: \(ms(result.started - queued)), " +
            "read: \(ms(result.finished - result.started)), main thread: \(ms(resumed - result.finished)), desktop scan: \(result.scanned))")
    }
    return result.windows
}

/// Give a native tab swap a chance to keep the stroke, but never leave a closed window outlined
/// behind a slow WindowServer query. The deadline must run independently of the lookup queue.
func fetchWindowInSamePlace(
    _ rect: Rect, ownerPid: pid_t, except windowId: CGWindowID,
    fetch: @escaping @Sendable () -> [[String: Any]] = {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    },
) async -> CGWindowID? {
    let reply = JobContinuation<CGWindowID?>()
    return try? await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            guard reply.set(continuation) else { return }
            // Allow roughly one 120 Hz frame. A late match cannot bring back the old outline.
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .milliseconds(8)) {
                reply.resume(returning: nil)
            }
            tabLookupQueue.async {
                guard reply.isAwaitingResult else { return }
                reply.resume(returning: windowInSamePlace(rect, ownerPid: ownerPid, except: windowId, in: fetch()))
            }
        }
    } onCancel: {
        reply.cancel()
    }
}

func windowInSamePlace(_ rect: Rect, ownerPid: pid_t, except windowId: CGWindowID, in infos: [[String: Any]]) -> CGWindowID? {
    for info in infos {
        guard info[kCGWindowLayer as String] as? Int == 0,
              let id = info[kCGWindowNumber as String] as? CGWindowID, id != windowId,
              let snapshot = WindowServerSnapshot(info),
              snapshot.pid == ownerPid, snapshot.isOnScreen, snapshot.alpha > 0, snapshot.rect == rect else { continue }
        return id
    }
    return nil
}

private extension WindowServerSnapshot {
    init?(_ info: [String: Any]) {
        guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
              let rect = windowBounds(info), let alpha = info[kCGWindowAlpha as String] as? Double else { return nil }
        self.init(pid: pid, rect: rect, isOnScreen: info[kCGWindowIsOnscreen as String] as? Bool == true, alpha: alpha)
    }
}

private let windowServerRectsQueue = DispatchQueue(label: "AeroSpace.windowServerRects", qos: .userInitiated)

/// Same as ``windowServerRects``, off the caller's thread: the main thread can do other work while the window server
/// answers. Returns right away if there's nothing to ask
func fetchWindowServerRectsAsync(_ windowIds: [CGWindowID]) async -> [CGWindowID: Rect] {
    if windowIds.isEmpty { return [:] }
    return await withCheckedContinuation { continuation in
        windowServerRectsQueue.async { continuation.resume(returning: windowServerRects(windowIds)) }
    }
}

/// Same as the other ``fetchWindowServerRectsAsync``, but a cancelled task doesn't wait for the window server: a refresh
/// that is replaced meanwhile gives way to the next one right away. `fetch`: lets tests stand in for the window server
func fetchWindowServerRectsAsync(
    _ windowIds: [CGWindowID],
    _ cm: CancellationMode,
    fetch: @escaping @Sendable ([CGWindowID]) -> [CGWindowID: Rect] = windowServerRects,
) async throws -> [CGWindowID: Rect] {
    try checkCancellation(cm)
    if windowIds.isEmpty { return [:] }
    let job = RunLoopJob(cm)
    let continuation = JobContinuation<[CGWindowID: Rect]>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { cont in
            if !continuation.set(cont) { return }
            windowServerRectsQueue.async {
                do {
                    // Cancelled while the queue was busy: nobody waits for the answer
                    try job.checkCancellation()
                    continuation.resume(returning: fetch(windowIds))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    } onCancel: {
        job.cancel()
        if cm == .cancellable { continuation.cancel() }
    }
}

/// Which of `windowIds` the window server still knows as belonging to `ownerPid`. Used when an app's AX calls time out
/// (`kAXErrorCannotComplete`) so its live windows aren't falsely garbage-collected while genuinely closed ones still are
func windowServerKnownWindowIds(_ windowIds: [CGWindowID], ownerPid: pid_t) -> Set<CGWindowID> {
    guard let infos = windowDescriptions(windowIds) else { return Set(windowIds) }
    var result: Set<CGWindowID> = []
    for info in infos {
        guard let windowId = info[kCGWindowNumber as String] as? CGWindowID,
              let pid = info[kCGWindowOwnerPID as String] as? pid_t,
              pid == ownerPid
        else { continue }
        result.insert(windowId)
    }
    return result
}

/// Same as ``windowServerKnownWindowIds``, off the caller's thread with immediate cancellation
func fetchWindowServerKnownWindowIdsAsync(
    _ windowIds: [CGWindowID],
    ownerPid: pid_t,
    _ cm: CancellationMode,
    fetch: @escaping @Sendable ([CGWindowID], pid_t) -> Set<CGWindowID> = windowServerKnownWindowIds,
) async throws -> Set<CGWindowID> {
    try checkCancellation(cm)
    if windowIds.isEmpty { return [] }
    let job = RunLoopJob(cm)
    let continuation = JobContinuation<Set<CGWindowID>>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { cont in
            if !continuation.set(cont) { return }
            windowServerRectsQueue.async {
                do {
                    try job.checkCancellation()
                    continuation.resume(returning: fetch(windowIds, ownerPid))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    } onCancel: {
        job.cancel()
        if cm == .cancellable { continuation.cancel() }
    }
}

/// On-screen layer-0 windows owned by `pid`, in front-to-back order as reported by the window server.
/// Used as a fallback when an activated app doesn't answer `kAXFocusedWindowAttribute` in time
func windowServerOnScreenWindowIdsInFrontToBackOrder(forPid pid: pid_t) -> [CGWindowID] {
    guard let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return []
    }
    var result: [CGWindowID] = []
    for info in infos {
        guard let ownerPid = info[kCGWindowOwnerPID as String] as? pid_t, ownerPid == pid,
              let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
              let windowId = info[kCGWindowNumber as String] as? CGWindowID
        else { continue }
        result.append(windowId)
    }
    return result
}
