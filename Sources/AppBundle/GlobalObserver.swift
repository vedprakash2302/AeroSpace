import AppKit
import Common

enum GlobalObserver {
    private static func onNotif(_ notification: Notification) {
        let nsApp = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        let name = notification.name
        // Delivered on the main queue. Before the lock screen is filtered out: it's in front then
        let superseded = MainActor.assumeIsolated {
            if name == NSWorkspace.didUnhideApplicationNotification, let pid = nsApp?.processIdentifier,
               MacApp.allAppsMap[pid]?.hasActiveOptimisticHiddenTrue == true,
               PopupHandoff.supersedesVisibilityChange(of: pid, hidden: false)
            {
                return true
            }
            trackApp(name, nsApp)
            if name == NSWorkspace.activeSpaceDidChangeNotification {
                PopupHandoff.newRequest()
                invalidateDisplayVisibility()
            }
            return false
        }
        if superseded { return }
        // Third line of defence against lock screen window. See: closedWindowsCache
        // Second and third lines of defence are technically needed only to avoid potential flickering
        if nsApp?.bundleIdentifier == lockScreenAppBundleId {
            return
        }
        let notifName = name.rawValue
        let pid = nsApp?.processIdentifier
        Task.startUnstructured { @MainActor in
            if !TrayMenuModel.shared.isEnabled { return }
            let isActivation = notifName == NSWorkspace.didActivateApplicationNotification.rawValue
            if isActivation, let nsApp {
                if refreshAutoDetectedSharedWindows() {
                    updateTrayText()
                }
                // Opening our own Settings temporarily makes us a regular app, not a switch to another app.
                if pid != myPid { onAppActivatedForScratchpads(nsApp) }
            }
            // An activated app isn't hidden anymore
            if let pid, isActivation || notifName == NSWorkspace.didUnhideApplicationNotification.rawValue {
                try? await syncWindowsOfApp(pid: pid, isHidden: false)
            }
            if isActivation, let pid {
                // Switches to the app's workspace before the refresh, which asks every app for its windows
                scheduleCancellableCompleteRefreshSession(.globalObserver(notifName), optimisticallyPreLayoutWorkspaces: .ifFocusedWorkspaceHasWindowOf(pid))
            } else {
                scheduleCancellableCompleteRefreshSession(.globalObserver(notifName))
            }
        }
    }

    /// Keeps focusedBorderAppState up to date, right as macOS tells
    @MainActor
    private static func trackApp(_ name: Notification.Name, _ nsApp: NSRunningApplication?) {
        guard let pid = nsApp?.processIdentifier else { return }
        switch name {
            case NSWorkspace.didActivateApplicationNotification:
                AppSwitchShortcut.observedActivation(pid)
                clearTiledPopupHiddenForInvisibleWorkspace(pid: pid)
                MacApp.allAppsMap[pid]?.setOptimisticHidden(false, ttl: .milliseconds(250))
                MacApp.allAppsMap[pid]?.resetAxRefreshBackoff()
                if pid != myPid, nsApp?.bundleIdentifier != lockScreenAppBundleId, nsApp?.activationPolicy == .regular {
                    noteAppActivatedForFallbackSuppression(pid: pid)
                }
                focusedBorderAppState.appActivated(pid)
                FocusedWindowBorder.shared.hideUnlessOwned(by: pid)
                if nsApp?.bundleIdentifier == lockScreenAppBundleId {
                    // No refresh follows for the lock screen. It covers the windows anyway
                    FocusedWindowBorder.shared.hide()
                } else {
                    // macOS raises the windows of the app, maybe leaving the border that AeroSpace ordered earlier
                    // behind other windows, or the app raises its own windows. The refresh that follows orders the
                    // border again, unless the border goes away
                    FocusedWindowBorder.shared.invalidateOrder()
                    refreshPopupBorder(pid)
                }
            case NSWorkspace.didHideApplicationNotification:
                for window in MacWindow.allWindows where window.app.pid == pid { window.invalidateVisibility() }
                if let app = MacApp.allAppsMap[pid] {
                    let wasAlreadyHiddenByAeroSpace = app.hasActiveOptimisticHiddenTrue
                    let focusedWorkspace = storedFocusedWorkspace(forPid: pid)
                    app.setOptimisticHidden(true, ttl: .milliseconds(250))
                    if app.isScratchpadApp {
                        clearCachedNativeFocus(forPid: pid)
                        if TrayMenuModel.shared.isEnabled {
                            handleNativePopupHide(
                                pid: pid,
                                focusedWorkspace: focusedWorkspace,
                                wasAlreadyHiddenByAeroSpace: wasAlreadyHiddenByAeroSpace,
                            )
                        }
                    }
                }
                focusedBorderAppState.appHidden(pid)
            case NSWorkspace.didUnhideApplicationNotification:
                clearTiledPopupHiddenForInvisibleWorkspace(pid: pid)
                MacApp.allAppsMap[pid]?.setOptimisticHidden(false, ttl: .milliseconds(250))
                MacApp.allAppsMap[pid]?.resetAxRefreshBackoff()
                clearSuppressedFallback(forUnhiddenPid: pid)
                focusedBorderAppState.appUnhidden(pid)
                refreshPopupBorder(pid)
            case NSWorkspace.didTerminateApplicationNotification:
                for window in MacWindow.allWindows where window.app.pid == pid { window.invalidateVisibility(.destroyed) }
                clearTiledPopupHiddenForInvisibleWorkspace(pid: pid)
                focusedBorderAppState.appTerminated(pid)
            default: break
        }
    }

    /// The shortcut has already picked its pop-up. Start watching for it as soon as macOS acknowledges the unhide,
    /// without waiting for the app to answer the focus query in the next refresh.
    @MainActor private static func refreshPopupBorder(_ pid: pid_t) {
        guard config.focusedBorder.isEnabled, TrayMenuModel.shared.isEnabled,
              MacApp.allAppsMap[pid]?.isScratchpadApp == true, focusedBorderAppState.isInUse(pid, at: .now),
              let focused = globalFocus.windowOrNil, focused.app.pid == pid, focused.isFloating else { return }
        updateFocusedWindowBorder()
    }

    private static func onHideApp(_ notification: Notification) {
        let notifName = notification.name.rawValue
        let nsApp = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        let name = notification.name
        let superseded = MainActor.assumeIsolated {
            if let pid = nsApp?.processIdentifier, let app = MacApp.allAppsMap[pid],
               app.consumePendingHide(), PopupHandoff.supersedesVisibilityChange(of: pid, hidden: true)
            {
                app.unhideApp()
                return true
            }
            trackApp(name, nsApp)
            return false
        }
        if superseded { return }
        let pid = nsApp?.processIdentifier
        let appId = nsApp?.bundleIdentifier
        Task.startUnstructured { @MainActor in
            guard let token: RunSessionGuard = .isServerEnabled else { return }
            try await runLightSession(.globalObserver(notifName), token) {
                // This session may have been waiting for AX while a shortcut showed the same pop-up again.
                if let pid, let app = MacApp.allAppsMap[pid], app.isScratchpadApp, !app.isAppHidden { return }
                // Also when the app hid itself, e.g. cmd-h. A pop-up that AeroSpace hid was remembered already
                clearRecentlyLaunchedScratchpadApp(appId)
                rememberScratchpadSize(appId: appId)
                if let pid { try await syncWindowsOfApp(pid: pid, isHidden: true) }
                if config.automaticallyUnhideMacosHiddenApps {
                    let hiddenNormalApps = MacApp.allAppsMap.values.filter { $0.nsApp.isHidden && !$0.isScratchpadApp }
                    if let w = prevFocus?.windowOrNil,
                       w.macAppUnsafe.nsApp.isHidden,
                       !w.macAppUnsafe.isScratchpadApp,
                       // "Hide others" (cmd-alt-h) -> don't force focus
                       // "Hide app" (cmd-h) -> force focus
                       hiddenNormalApps.count == 1
                    {
                        // Force focus
                        _ = w.focusWindow()
                        w.nativeFocus()
                    }
                    for app in hiddenNormalApps {
                        app.unhideApp()
                    }
                }
            }
        }
    }

    private static func onSessionDidBecomeActive(_: Notification) {
        // Delivered on the main queue. Apps could be activated or hidden while the user was switched out, and the displays
        // could change
        invalidateMonitorInfosCache()
        MainActor.assumeIsolated {
            seedFocusedBorderAppState()
            invalidateDisplayVisibility()
        }
    }

    private static func onScreenParametersChanged(_: Notification) {
        // Delivered on the main queue
        invalidateMonitorInfosCache()
        MainActor.assumeIsolated { invalidateDisplayVisibility() }
        Task.startUnstructured { @MainActor in
            if !TrayMenuModel.shared.isEnabled { return }
            onDisplayConfigurationChanged()
        }
    }

    @MainActor private static func invalidateDisplayVisibility() {
        MacWindow.invalidateAllVisibility()
        // A change in usable screen area (e.g. the Dock) doesn't need to leave the border off until desk restore.
        updateFocusedWindowBorder()
    }

    @MainActor
    static func initObserver() {
        seedFocusedBorderAppState()
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main, using: onNotif)
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main, using: onNotif)
        nc.addObserver(forName: NSWorkspace.didHideApplicationNotification, object: nil, queue: .main, using: onHideApp)
        nc.addObserver(forName: NSWorkspace.didUnhideApplicationNotification, object: nil, queue: .main, using: onNotif)
        nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: onNotif)
        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main, using: onNotif)
        nc.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main, using: onSessionDidBecomeActive)
        for (name, event) in [
            (NSWorkspace.willSleepNotification, "The Mac goes to sleep"),
            (NSWorkspace.didWakeNotification, "The Mac woke up"),
            (NSWorkspace.screensDidSleepNotification, "The displays went to sleep"),
            (NSWorkspace.screensDidWakeNotification, "The displays woke up"),
        ] {
            let isDisplaysWake = name == NSWorkspace.screensDidWakeNotification
            nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    eventLog(event)
                    if isDisplaysWake { onDisplaysWoke() }
                }
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main,
            using: onScreenParametersChanged,
        )
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main,
        ) { _ in
            MainActor.assumeIsolated {
                if !TrayMenuModel.shared.isEnabled { return }
                onScreenUnlocked()
            }
        }

        startResizeLimitTap()

        // Global monitors are called on the main thread, in the order of the events
        NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { _ in
            MainActor.assumeIsolated { onLeftMouseDown() }
        }
        NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { _ in
            // AppKit's global monitor can trail the event tap by 20–37 ms. If the tap already saw a newer mouse-down
            // (rapid drag A -> release A -> drag B), do not let A's delayed release cancel B's border suppression or drag.
            let newerPressActive = isLeftMouseButtonDown
            let currentGen = currentMousePressGeneration()
            if !newerPressActive {
                MainActor.assumeIsolated { FocusedWindowBorder.shared.dragEnded(upGeneration: nil) }
            }
            if let gesture = MainActor.assumeIsolated({ takePopupMouseGesture() }) {
                Task.startUnstructured { @MainActor in await finishPopupMouseGesture(gesture) }
            }
            guard let token: RunSessionGuard = .isServerEnabled else {
                if !newerPressActive {
                    MainActor.assumeIsolated {
                        stopLimitingResizeWithMouse()
                        clearManipulatedWithMouse()
                    }
                }
                return
            }
            Task.startUnstructured { @MainActor in
                if newerPressActive {
                    _ = try await resetManipulatedWithMouseIfPossible(onlyIfPriorToPressGeneration: currentGen)
                    return
                }
                let endedDrag = try await resetManipulatedWithMouseIfPossible()
                let mouseLocation = mouseLocation
                let clickedMonitor = mouseLocation.monitorApproximation
                let isDesktopClickOnAnotherMonitor =
                    clickedMonitor.visibleRect.contains(mouseLocation) && clickedMonitor.visibleWorkspace != globalFocus.workspace
                switch leftMouseUpAction(isDesktopClickOnAnotherMonitor: isDesktopClickOnAnotherMonitor, endedDrag: endedDrag) {
                    case .focusClickedMonitor:
                        _ = try await runLightSession(.globalObserverLeftMouseUp, token) {
                            clickedMonitor.visibleWorkspace.focusWorkspace()
                        }
                    case .refresh:
                        // The click may have raised the focused window above another one without activating a different app
                        FocusedWindowBorder.shared.invalidateOrder()
                        scheduleCancellableCompleteRefreshSession(.globalObserverLeftMouseUp)
                    case .keepDragEndRefresh:
                        break
                }
            }
        }
    }
}

enum LeftMouseUpAction: Equatable {
    /// Detect clicks on desktop of different monitors
    case focusClickedMonitor
    /// Detect close button clicks for unfocused windows. Yes, kAXUIElementDestroyedNotification is that unreliable
    /// And trigger new window detection that could be delayed due to mouseDown event
    case refresh
    /// The end of the drag scheduled a refresh, which lays the windows out right away. Another refresh would cancel it
    /// before it starts, and the dropped window would snap into place only after the refresh asked every app for its
    /// windows
    case keepDragEndRefresh
}

/// `endedDrag`: see resetManipulatedWithMouseIfPossible
func leftMouseUpAction(isDesktopClickOnAnotherMonitor: Bool, endedDrag: Bool) -> LeftMouseUpAction {
    if isDesktopClickOnAnotherMonitor { return .focusClickedMonitor }
    return endedDrag ? .keepDragEndRefresh : .refresh
}
