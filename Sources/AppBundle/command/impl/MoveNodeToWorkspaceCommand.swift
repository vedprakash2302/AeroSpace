import Common

struct MoveNodeToWorkspaceCommand: Command {
    let args: MoveNodeToWorkspaceCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache: Bool = true

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        guard let window = target.windowOrNil else { return .fail(io.err(noWindowIsFocused)) }
        let subjectWs = window.nodeWorkspace
        let targetWorkspace: Workspace
        switch args.target.val {
            case .relative(let nextPrev):
                guard let subjectWs else { return .fail(io.err("Window \(window.windowId) doesn't belong to any workspace")) }
                let ws = getNextPrevWorkspace(
                    current: subjectWs,
                    isNext: nextPrev == .next,
                    wrapAround: args.wrapAround,
                    stdin: args.useStdin ? io.readStdin() : nil,
                    target: target,
                )
                guard let ws = ws.getOrNil(appendErrorTo: &io.stderr) else { return .fail }
                targetWorkspace = ws
            case .direct(let name):
                targetWorkspace = Workspace.get(byName: name.raw)
        }
        return await moveWindowToWorkspace(window, targetWorkspace, io, focusFollowsWindow: args.focusFollowsWindow, failIfNoop: args.failIfNoop)
    }
}

@MainActor
func moveWindowToWorkspace(_ window: Window, _ targetWorkspace: Workspace, _ io: CmdIo, focusFollowsWindow: Bool, failIfNoop: Bool, index: Int = INDEX_BIND_LAST) async -> BinaryExitCode {
    if window.nodeWorkspace == targetWorkspace {
        return switch failIfNoop {
            case true: .fail
            case false:
                .succ(io.err("Window '\(window.windowId)' already belongs to workspace '\(targetWorkspace.name)'. Tip: use --fail-if-noop to exit with non-zero code"))
        }
    }
    if let scratchpad = window.scratchpad {
        // Keep all windows of a pop-up app together on the same workspace since macOS shows and hides the app as a whole
        moveSiblingScratchpadWindows(
            of: window,
            scratchpad,
            to: targetWorkspace,
            reposition: focusFollowsWindow || targetWorkspace.isVisible,
            keepSticky: window.isSticky,
            preserveTiledSiblings: true,
        )
    }
    if window.parent is MacosHiddenAppsWindowsContainer {
        window.prevTilingSlot = nil
        window.bind(to: targetWorkspace.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
        guard focusFollowsWindow else { return .succ }
        if window.scratchpad != nil { clearTiledPopupHiddenForInvisibleWorkspace(pid: window.app.pid) }
        if window.app.isAppHidden {
            guard window.app.unhideApp() else {
                return .fail(io.err("Failed to unhide window with ID \(window.windowId)"))
            }
        }
        if !config.automaticallyUnhideMacosHiddenApps {
            try? await syncWindowsOfApp(pid: window.app.pid, isHidden: false)
        }
        return .from(bool: window.focusWindow())
    }
    let targetContainer: NonLeafTreeNodeObject = window.isFloating
        ? targetWorkspace.floatingWindowsContainer
        : targetWorkspace.rootTilingContainer
    window.bind(to: targetContainer, adaptiveWeight: WEIGHT_AUTO, index: index)
    if focusFollowsWindow && window.scratchpad != nil && window.app.isAppHidden {
        clearTiledPopupHiddenForInvisibleWorkspace(pid: window.app.pid)
        guard window.app.unhideApp() else {
            return .fail(io.err("Failed to unhide window with ID \(window.windowId)"))
        }
    }
    return .from(bool: focusFollowsWindow ? window.focusWindow() : true)
}
