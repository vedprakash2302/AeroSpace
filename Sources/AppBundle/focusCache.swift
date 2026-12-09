import Common

@MainActor private var lastKnownNativeFocusedWindowId: OpaqueWindowId? = nil

/// The data should flow (from nativeFocused to focused) and
///                      (from nativeFocused to lastKnownNativeFocusedWindowId)
/// Alternative names: takeFocusFromMacOs, syncFocusFromMacOs
/// macOS focused the window, as far as AeroSpace knows
@MainActor func isKnownNativeFocused(_ window: Window) -> Bool {
    window.windowId == lastKnownNativeFocusedWindowId
}

@MainActor func updateFocusCache(_ nativeFocused: Window?) {
    if nativeFocused?.parent is MacosPopupWindowsContainer {
        return
    }
    if nativeFocused?.windowId != lastKnownNativeFocusedWindowId {
        onNativeFocusChangedForScratchpads(from: lastKnownNativeFocusedWindowId.flatMap(Window.get(byId:)), to: nativeFocused)
        _ = nativeFocused?.focusWindow()
        lastKnownNativeFocusedWindowId = nativeFocused?.windowId
    }
    nativeFocused?.macAppUnsafe.lastFocusedNativeWindowOpaqueId = nativeFocused?.windowId
}
