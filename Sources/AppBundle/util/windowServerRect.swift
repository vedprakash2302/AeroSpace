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
    if windowIds.isEmpty { return [:] }
    // The array holds the ids themselves, not NSNumbers
    var ids: [UnsafeRawPointer?] = unsafe windowIds.map { unsafe UnsafeRawPointer(bitPattern: UInt($0)) }
    guard let array = unsafe CFArrayCreate(nil, &ids, ids.count, nil),
          let infos = CGWindowListCreateDescriptionFromArray(array) as? [[String: Any]]
    else { return [:] }
    var result: [CGWindowID: Rect] = [:]
    for info in infos {
        guard let windowId = info[kCGWindowNumber as String] as? CGWindowID,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds)
        else { continue }
        result[windowId] = Rect(topLeftX: rect.minX, topLeftY: rect.minY, width: rect.width, height: rect.height)
    }
    return result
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
