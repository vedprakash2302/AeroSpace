import AppKit
import Common

struct LayoutCommand: Command {
    let args: LayoutCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = true

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        if args.forNextDetectedWindow {
            if let it = args.toggleBetween.val.singleOrNil() {
                global_layoutForNextDetectedWindow = it
                return .succ
            } else {
                return .fail(io.err(bugPrompt()))
            }
        }
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }

        let node: ConventionalWindowParentCases
        switch args.root ? nil : target.windowOrNil {
            case let window?:
                switch window.windowParentCases {
                    case .floatingWindowsContainer(let it):
                        node = .floatingWindowsContainer(it)
                    case .tilingContainer:
                        guard let (parent, _) = window.nearestAliveTilingParent() else { return .fail(io.err(bugPrompt())) }
                        node = .tilingContainer(parent)
                    case .macosFullscreenWindowsContainer,
                         .macosHiddenAppsWindowsContainer,
                         .macosMinimizedWindowsContainer:
                        let msg = "Can't change layout for macOS minimized, fullscreen windows or windows or hidden apps. " +
                            "This behavior is subject to change"
                        return .fail(io.err(msg))
                    case nil, .macosPopupWindowsContainer:
                        return .fail(io.err(bugPrompt()))
                }
            case nil:
                node = .tilingContainer(target.workspace.rootTilingContainer)
        }

        let targetDescription = args.toggleBetween.val.first(where: { !node.matchesDescription($0) })
            ?? args.toggleBetween.val.first.orDie()
        if node.matchesDescription(targetDescription) {
            switch args.failIfNoop {
                case true: return .fail
                case false:
                    let msg = "Already in the requested \(targetDescription.rawValue) mode. " +
                        "Tip: use --fail-if-noop to exit with non-zero exit code"
                    return .succ(io.err(msg))
            }
        }
        switch targetDescription {
            case .h_accordion:
                return changeTilingLayout(io, targetLayout: .accordion, targetOrientation: .h, node: node)
            case .v_accordion:
                return changeTilingLayout(io, targetLayout: .accordion, targetOrientation: .v, node: node)
            case .h_tiles:
                return changeTilingLayout(io, targetLayout: .tiles, targetOrientation: .h, node: node)
            case .v_tiles:
                return changeTilingLayout(io, targetLayout: .tiles, targetOrientation: .v, node: node)
            case .accordion:
                return changeTilingLayout(io, targetLayout: .accordion, targetOrientation: nil, node: node)
            case .tiles:
                return changeTilingLayout(io, targetLayout: .tiles, targetOrientation: nil, node: node)
            case .horizontal:
                return changeTilingLayout(io, targetLayout: nil, targetOrientation: .h, node: node)
            case .vertical:
                return changeTilingLayout(io, targetLayout: nil, targetOrientation: .v, node: node)
            case .tiling:
                guard let window = target.windowOrNil else { return .fail(io.err(noWindowIsFocused)) }
                switch node {
                    case .tilingContainer:
                        return .succ // Nothing to do
                    case .floatingWindowsContainer(let container):
                        guard let workspace = container.nodeWorkspace else { return .fail(io.err(bugPrompt())) }
                        if window.scratchpad != nil {
                            if workspace.isVisible && window.app.isAppHidden {
                                guard window.app.unhideApp() else {
                                    return .fail(io.err("Failed to unhide window with ID \(window.windowId)"))
                                }
                            }
                            rememberPreTilingPopupFrame(window, in: workspace)
                            if workspace.isVisible {
                                clearTiledPopupHiddenForInvisibleWorkspace(pid: window.app.pid)
                            } else if window.app.isAppHidden {
                                markTiledPopupHiddenForInvisibleWorkspace(pid: window.app.pid)
                            }
                            clearStickyOnAllPopupWindows(pid: window.app.pid)
                        }
                        window.isSticky = false // Sticky windows are always floating
                        forgetFloatingFill(window)
                        window.lastFloatingSize = (try? await window.getAxSize(.nonCancellable)) ?? window.lastFloatingSize
                        do {
                            try await window.relayoutWindow(on: workspace, .nonCancellable, forceTile: true)
                        } catch {
                            return .fail(io.err(bugPrompt()))
                        }
                        if window.scratchpad != nil {
                            markTemporarilyTiledPopup(window.windowId)
                            eventLog("Pop-up \(window.logDescription) tiled on workspace \(workspace.name)")
                            if isInteractiveUserAction {
                                PopupStatusHud.shared.show(
                                    symbol: "rectangle.split.2x1",
                                    title: "\(window.app.displayName) tiled",
                                    subtitle: "Stays open on workspace \(workspace.name)",
                                    on: workspace.workspaceMonitorInfo,
                                )
                            }
                        }
                        return .succ
                }
            case .floating:
                guard let window = target.windowOrNil else { return .fail(io.err(noWindowIsFocused)) }
                let workspace = target.workspace
                let wasTiledPopup = window.scratchpad != nil && window.parent is TilingContainer
                let prevMru = wasTiledPopup ? workspace.mostRecentWindowInMruOrder : nil
                if window.scratchpad != nil {
                    clearTemporarilyTiledPopup(window.windowId)
                }
                window.bindAsFloatingWindow(to: workspace)
                if window.scratchpad != nil {
                    let stillHasTiledWindow = Workspace.all.flatMap(\.allLeafWindowsRecursive).contains {
                        $0.app.pid == window.app.pid && $0.isPresentForPopupKeepOpen && $0.scratchpad != nil && (
                            $0.parent is TilingContainer ||
                            $0.isTemporarilyTiledPopupInFullscreenContainer ||
                            ($0.parent is MacosHiddenAppsWindowsContainer && isTemporarilyTiledPopup($0.windowId))
                        )
                    }
                    if !stillHasTiledWindow {
                        clearTiledPopupHiddenForInvisibleWorkspace(pid: window.app.pid)
                    }
                }
                if wasTiledPopup {
                    window.isFullscreen = false
                    let staysVisible = window.app.isPopupKeptOpen || isPopupAppEffectivelyFocused(pid: window.app.pid, app: window.app)
                    if staysVisible {
                        if !restorePreTilingPopupFrame(window, in: workspace), let size = window.lastFloatingSize {
                            window.setAxFrame(nil, size)
                        }
                    }
                    if let prevMru, prevMru !== window, prevMru.nodeWorkspace == workspace {
                        prevMru.markAsMostRecentChild()
                    }
                    eventLog("Pop-up \(window.logDescription) floated back to pop-up")
                    if !staysVisible {
                        hidePopupAppIfInactive(window.app, reason: "floated back to pop-up")
                    } else if isInteractiveUserAction && !window.app.isPopupKeptOpenOnAnyWorkspace {
                        PopupStatusHud.shared.show(
                            symbol: "rectangle.center.inset.filled",
                            title: "\(window.app.displayName) back to pop-up",
                            subtitle: "Auto-hides when you switch away",
                            on: workspace.workspaceMonitorInfo,
                        )
                    }
                } else if let size = window.lastFloatingSize {
                    window.setAxFrame(nil, size)
                }
                return .succ
        }
    }
}

@MainActor var global_layoutForNextDetectedWindow: LayoutCmdArgs.LayoutDescription? = nil

@MainActor private func changeTilingLayout(
    _ io: CmdIo,
    targetLayout: Layout?,
    targetOrientation: Orientation?,
    node: ConventionalWindowParentCases,
) -> BinaryExitCode {
    switch node {
        case .floatingWindowsContainer:
            return .fail(io.err("The window is non-tiling"))
        case .tilingContainer(let parent):
            let targetOrientation = targetOrientation ?? parent.orientation
            let targetLayout = targetLayout ?? parent.layout
            parent.layout = targetLayout
            parent.changeOrientation(targetOrientation)
            return .succ
    }
}

extension ConventionalWindowParentCases {
    fileprivate func matchesDescription(_ layout: LayoutCmdArgs.LayoutDescription) -> Bool {
        return switch layout {
            case .accordion:   tilingContainerOrNil?.layout == .accordion
            case .tiles:       tilingContainerOrNil?.layout == .tiles
            case .horizontal:  tilingContainerOrNil?.orientation == .h
            case .vertical:    tilingContainerOrNil?.orientation == .v
            case .h_accordion: tilingContainerOrNil.map { $0.layout == .accordion && $0.orientation == .h } == true
            case .v_accordion: tilingContainerOrNil.map { $0.layout == .accordion && $0.orientation == .v } == true
            case .h_tiles:     tilingContainerOrNil.map { $0.layout == .tiles && $0.orientation == .h } == true
            case .v_tiles:     tilingContainerOrNil.map { $0.layout == .tiles && $0.orientation == .v } == true
            case .tiling:      tilingContainerOrNil != nil
            case .floating:    floatingWindowsContainerOrNil != nil
        }
    }
}
