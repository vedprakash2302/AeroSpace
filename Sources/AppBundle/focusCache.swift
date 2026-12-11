import AppKit
import Common

@MainActor private var lastKnownNativeFocusedWindowId: OpaqueWindowId? = nil

/// When AeroSpace hides an active pop-up (e.g. during a workspace switch), macOS automatically activates another app as
/// fallback. AeroSpace must not follow that fallback back to the old workspace.
/// - `expectedFocusWindowId == nil` (switched to an empty workspace): sync `lastKnownNativeFocusedWindowId` to the
///   fallback window without calling `focusWindow()`.
/// - `expectedFocusWindowId != nil` (switched to a workspace with a window whose async `nativeFocus()` may still be in
///   flight): ignore transient activations of windows on invisible workspaces until `expectedFocusWindowId` activates.
private struct SuppressedFallbackFocus {
    let hiddenPids: Set<pid_t>
    let expectedFocusWindowId: OpaqueWindowId?
    let until: ContinuousClock.Instant
}

@MainActor private var suppressedFallbackAfterPopupHide: SuppressedFallbackFocus? = nil

@MainActor func suppressFallbackActivationAfterPopupHide(
    hiddenPids: Set<pid_t>,
    expectedFocusWindowId: OpaqueWindowId?,
    now: ContinuousClock.Instant = .now,
) {
    suppressedFallbackAfterPopupHide = SuppressedFallbackFocus(
        hiddenPids: hiddenPids,
        expectedFocusWindowId: expectedFocusWindowId,
        until: now + .milliseconds(500),
    )
}

@MainActor func clearSuppressedFallbackAfterPopupHide() {
    suppressedFallbackAfterPopupHide = nil
}

/// The data should flow (from nativeFocused to focused) and
///                      (from nativeFocused to lastKnownNativeFocusedWindowId)
/// Alternative names: takeFocusFromMacOs, syncFocusFromMacOs
/// macOS focused the window, as far as AeroSpace knows
@MainActor func isKnownNativeFocused(_ window: Window) -> Bool {
    window.windowId == lastKnownNativeFocusedWindowId
}

@MainActor func updateFocusCache(_ nativeFocused: Window?, now: ContinuousClock.Instant = .now) {
    if nativeFocused?.parent is MacosPopupWindowsContainer {
        return
    }
    if let suppressed = suppressedFallbackAfterPopupHide {
        if now >= suppressed.until {
            suppressedFallbackAfterPopupHide = nil
        } else if let nativeFocused {
            if nativeFocused.windowId == suppressed.expectedFocusWindowId || nativeFocused.scratchpad != nil {
                suppressedFallbackAfterPopupHide = nil
            } else if !suppressed.hiddenPids.contains(nativeFocused.app.pid) {
                if suppressed.expectedFocusWindowId == nil {
                    suppressedFallbackAfterPopupHide = nil
                    lastKnownNativeFocusedWindowId = nativeFocused.windowId
                    (nativeFocused.app as? MacApp)?.lastFocusedNativeWindowOpaqueId = nativeFocused.windowId
                    return
                } else if nativeFocused.nodeWorkspace?.isVisible == false {
                    return
                } else {
                    suppressedFallbackAfterPopupHide = nil
                }
            }
        } else if suppressed.expectedFocusWindowId == nil {
            // macOS fell back to an app without windows (e.g. Finder desktop)
            suppressedFallbackAfterPopupHide = nil
        } else {
            return
        }
    }
    if nativeFocused?.windowId != lastKnownNativeFocusedWindowId {
        onNativeFocusChangedForScratchpads(from: lastKnownNativeFocusedWindowId.flatMap(Window.get(byId:)), to: nativeFocused)
        _ = nativeFocused?.focusWindow()
        lastKnownNativeFocusedWindowId = nativeFocused?.windowId
    }
    (nativeFocused?.app as? MacApp)?.lastFocusedNativeWindowOpaqueId = nativeFocused?.windowId
}
