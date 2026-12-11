import AppKit
import Common

@MainActor private var lastKnownNativeFocusedWindowId: OpaqueWindowId? = nil

/// When AeroSpace hides an active pop-up (e.g. during a workspace switch), macOS automatically activates another app as
/// fallback. AeroSpace must not follow that fallback back to the old workspace.
/// - `expectedFocusWindowId == nil` (switched to an empty workspace): sync `lastKnownNativeFocusedWindowId` to the
///   fallback window without calling `focusWindow()`, keeping suppression across `nil` or outgoing-app samples.
/// - `expectedFocusWindowId != nil` (switched to a workspace with a window whose async `nativeFocus()` may still be in
///   flight): ignore transient activations of other non-pop-up windows until `expectedFocusWindowId` activates.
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
    let until = now + .milliseconds(500)
    if let existing = suppressedFallbackAfterPopupHide, existing.expectedFocusWindowId == expectedFocusWindowId, now < existing.until {
        suppressedFallbackAfterPopupHide = SuppressedFallbackFocus(
            hiddenPids: existing.hiddenPids.union(hiddenPids),
            expectedFocusWindowId: expectedFocusWindowId,
            until: max(existing.until, until),
        )
    } else {
        suppressedFallbackAfterPopupHide = SuppressedFallbackFocus(
            hiddenPids: hiddenPids,
            expectedFocusWindowId: expectedFocusWindowId,
            until: until,
        )
    }
}

@MainActor func clearSuppressedFallbackAfterPopupHide() {
    suppressedFallbackAfterPopupHide = nil
}

/// Whether AeroSpace just hid an active pop-up while activating an explicit target window of another app whose activation
/// is still in flight. During this brief window, transient macOS fallback app activations must not dismiss the incoming pop-up
@MainActor func isAwaitingExpectedFocusAfterPopupHide(
    forActivatedPid pid: pid_t,
    now: ContinuousClock.Instant = .now,
) -> Bool {
    guard let suppressed = suppressedFallbackAfterPopupHide, now < suppressed.until else { return false }
    guard let expectedId = suppressed.expectedFocusWindowId else { return false }
    guard let expectedWindow = Window.get(byId: expectedId) else { return false }
    return expectedWindow.app.pid != pid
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
        } else if let expectedId = suppressed.expectedFocusWindowId, Window.get(byId: expectedId) == nil {
            suppressedFallbackAfterPopupHide = nil
        } else if let nativeFocused {
            if suppressed.hiddenPids.contains(nativeFocused.app.pid) {
                return
            } else if nativeFocused.windowId == suppressed.expectedFocusWindowId || nativeFocused.scratchpad != nil {
                suppressedFallbackAfterPopupHide = nil
            } else if suppressed.expectedFocusWindowId == nil {
                suppressedFallbackAfterPopupHide = nil
                lastKnownNativeFocusedWindowId = nativeFocused.windowId
                (nativeFocused.app as? MacApp)?.lastFocusedNativeWindowOpaqueId = nativeFocused.windowId
                return
            } else {
                return
            }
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
