import AppKit

/// The window's frame as the window server has it. Unlike the frame from accessibility, it doesn't need an answer from the
/// app, which can be busy for a long time, e.g. while the user resizes its window. The coordinates are the same
func windowServerRect(_ windowId: CGWindowID) -> Rect? {
    // The array holds the ids themselves, not NSNumbers
    var ids: [UnsafeRawPointer?] = unsafe [UnsafeRawPointer(bitPattern: UInt(windowId))]
    guard let array = unsafe CFArrayCreate(nil, &ids, 1, nil),
          let info = (CGWindowListCreateDescriptionFromArray(array) as? [[String: Any]])?.first,
          let bounds = info[kCGWindowBounds as String] as? NSDictionary,
          let rect = CGRect(dictionaryRepresentation: bounds)
    else { return nil }
    return Rect(topLeftX: rect.minX, topLeftY: rect.minY, width: rect.width, height: rect.height)
}
