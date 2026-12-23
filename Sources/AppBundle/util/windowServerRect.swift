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
private let visibilityQueue = DispatchQueue(label: "Aeroman.windowVisibility", qos: .userInitiated)

func fetchWindowSnapshots(_ ids: [CGWindowID]) async -> [CGWindowID: WindowServerSnapshot] {
    if ids.isEmpty || Task.isCancelled { return [:] }
    return await withCheckedContinuation { continuation in
        visibilityQueue.async {
            var result: [CGWindowID: WindowServerSnapshot] = [:]
            for info in windowDescriptions(ids) ?? [] {
                guard let id = info[kCGWindowNumber as String] as? CGWindowID,
                      let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                      let rect = windowBounds(info), let alpha = info[kCGWindowAlpha as String] as? Double else { continue }
                result[id] = WindowServerSnapshot(pid: pid, rect: rect, isOnScreen: info[kCGWindowIsOnscreen as String] as? Bool == true, alpha: alpha)
            }
            continuation.resume(returning: result)
        }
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
