import AppKit
import Common

@MainActor private var lastKnownNativeFocusedWindowId: OpaqueWindowId? = nil

/// When AeroSpace hides an active pop-up (e.g. during a workspace switch), macOS automatically activates another app as
/// fallback. AeroSpace must not follow that fallback back to the old workspace.
/// - `expectedFocusWindowId == nil` (switched to an empty workspace): sync `lastKnownNativeFocusedWindowId` to the
///   fallback window without calling `focusWindow()`, keeping suppression across `nil` or outgoing-app samples.
/// - `expectedFocusWindowId != nil` (switched to a workspace with a window whose async `nativeFocus()` may still be in
///   flight): ignore transient activations of other non-pop-up windows until `expectedFocusWindowId` activates.
private struct CapturedFallbackActivation {
    let pid: pid_t
    let generation: UInt64
    let until: ContinuousClock.Instant
}

private struct SuppressedFallbackFocus {
    let hiddenPids: Set<pid_t>
    let expectedFocusWindowId: OpaqueWindowId?
    let until: ContinuousClock.Instant
    let capturedFallback: CapturedFallbackActivation?
}

@MainActor private var appActivationGeneration: UInt64 = 0
@MainActor private var suppressedFallbackAfterPopupHide: SuppressedFallbackFocus? = nil

@MainActor func suppressFallbackActivationAfterPopupHide(
    hiddenPids: Set<pid_t>,
    expectedFocusWindowId: OpaqueWindowId?,
    now: ContinuousClock.Instant = .now,
) {
    for pid in hiddenPids {
        clearCachedNativeFocus(forPid: pid)
    }
    let until = now + .milliseconds(500)
    if let existing = suppressedFallbackAfterPopupHide, existing.expectedFocusWindowId == expectedFocusWindowId, now < existing.until {
        suppressedFallbackAfterPopupHide = SuppressedFallbackFocus(
            hiddenPids: existing.hiddenPids.union(hiddenPids),
            expectedFocusWindowId: expectedFocusWindowId,
            until: max(existing.until, until),
            capturedFallback: existing.capturedFallback,
        )
    } else {
        suppressedFallbackAfterPopupHide = SuppressedFallbackFocus(
            hiddenPids: hiddenPids,
            expectedFocusWindowId: expectedFocusWindowId,
            until: until,
            capturedFallback: nil,
        )
    }
}

@MainActor func clearSuppressedFallbackAfterPopupHide() {
    suppressedFallbackAfterPopupHide = nil
}

/// Records a macOS regular-app activation so a prompt fallback activation whose first AX focus query finishes slowly
/// (> 500 ms) is still recognized as that fallback, while any subsequent user app activation immediately ends suppression
@MainActor func noteAppActivatedForFallbackSuppression(pid: pid_t, now: ContinuousClock.Instant = .now) {
    appActivationGeneration &+= 1
    guard let suppressed = suppressedFallbackAfterPopupHide else { return }
    if suppressed.hiddenPids.contains(pid) { return }
    if suppressed.capturedFallback != nil {
        // A second app activated after the fallback (e.g. user explicitly switched apps): stop suppressing
        suppressedFallbackAfterPopupHide = nil
    } else if now < suppressed.until {
        // Capture even when `pid` matches `expectedFocusWindowId`'s app: if the fallback and destination windows belong
        // to the same app, AX resolution disambiguates them by window ID when the slow sample arrives
        suppressedFallbackAfterPopupHide = SuppressedFallbackFocus(
            hiddenPids: suppressed.hiddenPids,
            expectedFocusWindowId: suppressed.expectedFocusWindowId,
            until: suppressed.until,
            capturedFallback: CapturedFallbackActivation(
                pid: pid,
                generation: appActivationGeneration,
                until: now + .seconds(5),
            ),
        )
    } else {
        suppressedFallbackAfterPopupHide = nil
    }
}

/// Clears `lastKnownNativeFocusedWindowId` if it belongs to `pid`, so a later Dock/Cmd-Tab activation of the same pop-up
/// still runs summon + `focusWindow()` even when macOS fell back to a windowless app (e.g. Finder with no windows)
@MainActor func clearCachedNativeFocus(forPid pid: pid_t) {
    if let lastId = lastKnownNativeFocusedWindowId,
       let lastWindow = Window.get(byId: lastId),
       lastWindow.app.pid == pid
    {
        lastKnownNativeFocusedWindowId = nil
    }
}

/// Removes `pid` from active fallback suppression once macOS reports the app was explicitly unhidden
@MainActor func clearSuppressedFallback(forUnhiddenPid pid: pid_t) {
    guard let suppressed = suppressedFallbackAfterPopupHide, suppressed.hiddenPids.contains(pid) else { return }
    let remaining = suppressed.hiddenPids.subtracting([pid])
    if remaining.isEmpty {
        suppressedFallbackAfterPopupHide = nil
    } else {
        suppressedFallbackAfterPopupHide = SuppressedFallbackFocus(
            hiddenPids: remaining,
            expectedFocusWindowId: suppressed.expectedFocusWindowId,
            until: suppressed.until,
            capturedFallback: suppressed.capturedFallback,
        )
    }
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
    if let nativeFocused, PopupHandoff.ignoresFocusSample(nativeFocused, now: now) { return }
    if let suppressed = suppressedFallbackAfterPopupHide {
        let liveCaptured = suppressed.capturedFallback.flatMap { captured in
            captured.generation == appActivationGeneration && now < captured.until ? captured : nil
        }
        let matchesCapturedFallback: Bool = if let liveCaptured {
            nativeFocused.map { $0.app.pid == liveCaptured.pid } ?? true
        } else {
            false
        }
        if !matchesCapturedFallback && now >= suppressed.until {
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
            for pid in suppressed.hiddenPids {
                clearCachedNativeFocus(forPid: pid)
            }
            return
        }
    }
    if let nativeFocused, nativeFocused.windowId == lastKnownNativeFocusedWindowId,
       focusedBorderAppState.expectedWindow != nil, nativeFocused.lifeStatus == .alive,
       nativeFocused.nodeWorkspace?.isVisible == true, !nativeFocused.isHiddenPopup,
       focusedBorderAppState.shouldReconcile(nativeFocused.windowId, insteadOf: globalFocus.windowOrNil?.windowId, pid: nativeFocused.app.pid)
    {
        // A -> request B -> still A. The native ID didn't change, but the logical focus and border must.
        lastKnownNativeFocusedWindowId = nil
    }
    if nativeFocused?.windowId != lastKnownNativeFocusedWindowId {
        onNativeFocusChangedForScratchpads(from: lastKnownNativeFocusedWindowId.flatMap(Window.get(byId:)), to: nativeFocused)
        _ = nativeFocused?.focusWindow()
        lastKnownNativeFocusedWindowId = nativeFocused?.windowId
    }
    (nativeFocused?.app as? MacApp)?.lastFocusedNativeWindowOpaqueId = nativeFocused?.windowId
}
