import AppKit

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
