@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct BorderGeometryTest {
    init() { setUpWorkspacesForTests() }

    @Test func resizeSlackCoversAStepOfTheMovingEdgesOnly() {
        let old = Rect(topLeftX: 100, topLeftY: 100, width: 500, height: 400)
        let interval = Duration.milliseconds(8)
        let grown = Rect(topLeftX: 100, topLeftY: 100, width: 506, height: 400)
        assertEquals(ResizeSlack.after(step: old, grown, interval: interval), ResizeSlack(right: 6, stroke: 6))
        assertEquals(ResizeSlack.after(step: grown, old, interval: interval), ResizeSlack(stroke: 6)) // Shrinks: only inwards
        let left = Rect(topLeftX: 96, topLeftY: 100, width: 504, height: 402)
        assertEquals(ResizeSlack.after(step: old, left, interval: interval), ResizeSlack(left: 4, bottom: 2, stroke: 6))
        let fast = Rect(topLeftX: 100, topLeftY: 100, width: 530, height: 400)
        assertEquals(ResizeSlack.after(step: old, fast, interval: interval), ResizeSlack(right: 6, stroke: 6)) // Never a flash
        let jump = Rect(topLeftX: 100, topLeftY: 100, width: 900, height: 400)
        assertEquals(ResizeSlack.after(step: old, jump, interval: interval), .none)
        assertEquals(ResizeSlack.after(step: old, grown, interval: .milliseconds(120)), .none)
        assertEquals(ResizeSlack.after(step: old, old, interval: interval), .none)
    }

    @Test func fullscreenKeyFollowsTheMonitorAndGapPolicyWithoutChangingTheTilingSlot() async throws {
        let workspace = Workspace.get(byName: name)
        let tile = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        _ = tile.focusWindow()
        tile.isFullscreen = true
        config.gaps.outer = .init(left: 28, bottom: 28, top: 16, right: 28)
        try await workspace.layoutWorkspace()
        let first = try #require(tile.borderLayoutRect)
        #expect(first == (try await tile.getAxRect(.nonCancellable)))
        #expect(tile.lastAppliedLayoutPhysicalRect == nil)
        let external = ExternalMonitor()
        let second = tile.fullscreenRect(on: external)
        #expect(second == Rect(topLeftX: -1892, topLeftY: -184, width: 1864, height: 1036))
        #expect(first != second)
        tile.noOuterGapsInFullscreen = true
        try await workspace.layoutWorkspace()
        #expect(tile.borderLayoutRect == mainMonitorInfo.visibleRect)
        #expect(tile.fullscreenRect(on: external) == external.visibleRect)
    }

    @Test func sharedDisplayEdgesStayOnTheOwningDisplay() {
        let left = ExternalMonitor().visibleRect
        let right = mainMonitorInfo.visibleRect
        for display in [left, right] {
            let full = BorderGeometry(around: display, width: 4, display: display, neighbors: [])
            #expect(full.bounds == display)
            #expect(full.drawAbove)
        }
        let nearSeam = Rect(topLeftX: -802, topLeftY: 50, width: 800, height: 600)
        let geometry = BorderGeometry(around: nearSeam, width: 4, display: left, neighbors: [])
        #expect(geometry.bounds == Rect(topLeftX: -806, topLeftY: 46, width: 806, height: 608))
        #expect(geometry.drawAbove)
    }

    @Test func adjacentTilesShareOneStrokeAndKeepLargerGaps() async throws {
        let workspace = Workspace.get(byName: name)
        let left = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        let right = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)
        _ = left.focusWindow()
        config.focusedBorder.width = 4
        config.gaps.outer = .init(left: 18, bottom: 18, top: 18, right: 18)
        for gap in [0, 2, 4, 32] {
            config.gaps.inner = .init(vertical: gap, horizontal: gap)
            try await workspace.layoutWorkspace()
            let a = try #require(left.lastAppliedLayoutPhysicalRect)
            let b = try #require(right.lastAppliedLayoutPhysicalRect)
            let l = left.borderGeometry(around: a, width: 4)
            let r = right.borderGeometry(around: b, width: 4)
            #expect(b.minX - a.maxX == CGFloat(max(gap, 4)))
            #expect(l.bounds.maxX == a.maxX + 4)
            #expect(r.bounds.minX == b.minX - 4)
            #expect(l.bounds.minX == a.minX - 4)
            #expect(r.bounds.maxX == b.maxX + 4)
            #expect(!l.drawAbove && !r.drawAbove)
            _ = right.focusWindow()
            try await workspace.layoutWorkspace()
            #expect(left.lastAppliedLayoutPhysicalRect == a)
            #expect(right.lastAppliedLayoutPhysicalRect == b)
            _ = left.focusWindow()
        }
    }

    @Test func oddStrokeFillsEverySeamAndTracksLiveWidthChanges() async throws {
        let workspace = Workspace.get(byName: name)
        let root = workspace.rootTilingContainer
        let windows = [1, 2, 3].map { TestWindow.new(id: OpaqueWindowId(UInt64($0)), parent: root) }
        _ = windows[0].focusWindow()
        config.gaps = .zero
        for orientation in [Orientation.h, .v] {
            root.changeOrientation(orientation)
            for width in [3, 7, 1, 0] {
                config.focusedBorder.width = width
                try await workspace.layoutWorkspace()
                let frames = windows.compactMap(\.lastAppliedLayoutPhysicalRect)
                try #require(frames.count == 3)
                for (a, b) in zip(frames, frames.dropFirst()) {
                    let gap = orientation == .h ? b.minX - a.maxX : b.minY - a.maxY
                    #expect(abs(gap - CGFloat(width)) < 0.001)
                    if width > 0 {
                        let edge = orientation == .h ? a.maxX : a.maxY
                        #expect(edge == edge.rounded())
                    }
                }
                #expect(frames[0].minX == CGFloat(width))
                #expect(frames[0].minY == CGFloat(width))
                if width > 0 {
                    #expect(frames[2].maxX == 1920 - CGFloat(width))
                    #expect(frames[2].maxY == 1080 - CGFloat(width))
                }
            }
        }
        #expect(config.gaps == .zero)
    }

    @Test func displayOverridesAndMouseLimitsUseTheSameMinimum() async throws {
        let workspace = Workspace.get(byName: name)
        let left = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        let right = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)
        right.learnedMinimumSize = CGSize(width: 400, height: 200)
        _ = left.focusWindow()
        config.focusedBorder.width = 3
        config.gaps = .zero
        config.gaps.inner.horizontal = .perMonitor([.init(description: .main, value: 1)], default: 20)
        config.gaps.outer.top = .constant(24)
        let gaps = ResolvedGaps(gaps: config.gaps, monitor: mainMonitorInfo)
        #expect(gaps.inner.horizontal == 3)
        #expect(gaps.outer.top == 24)
        #expect(ResolvedGaps(gaps: config.gaps, monitor: ExternalMonitor()).inner.horizontal == 20)
        try await workspace.layoutWorkspace()
        let limits = try #require(left.edgeLimits(innerGaps: gaps.inner))
        assertEquals(limits.right, 1920 - 3 - 400 - 3)
        #expect(limits.left == 3)
    }

    @Test func fullscreenAndMaximumPopupLeaveJustTheBorderAtTheDisplayEdges() async throws {
        let workspace = Workspace.get(byName: name)
        let tile = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        _ = tile.focusWindow()
        tile.isFullscreen = true
        tile.noOuterGapsInFullscreen = true
        config.gaps.outer = .init(left: 28, bottom: 28, top: 16, right: 28)
        config.focusedBorder.width = 3
        try await workspace.layoutWorkspace()
        let inset = Rect(topLeftX: 3, topLeftY: 3, width: 1914, height: 1074)
        #expect(tile.borderLayoutRect == inset)
        #expect(tile.borderGeometry(around: inset, width: 3).bounds == mainMonitorInfo.visibleRect)
        let pad = Scratchpad(appId: "test.pad", widthPercent: 100, heightPercent: 100)
        #expect(scratchpadFrame(pad, monitorVisibleRect: mainMonitorInfo.visibleRect) == inset)
    }

    @Test func stackedTilesConstrainOnlyTheirSharedHorizontalEdge() {
        let tile = Rect(topLeftX: 40, topLeftY: 308, width: 700, height: 400)
        let above = Rect(topLeftX: 40, topLeftY: 40, width: 335, height: 266)
        let below = Rect(topLeftX: 415, topLeftY: 708, width: 325, height: 250)
        let border = BorderGeometry(around: tile, width: 4, display: mainMonitorInfo.visibleRect, neighbors: [above, below, tile])
        #expect(border.bounds == Rect(topLeftX: 36, topLeftY: 306, width: 708, height: 402))
        #expect(border.drawAbove)
    }

    @Test func refusedRaiseCorrectsLogicalFocusEvenThoughNativeIdNeverChanged() {
        let original = focusedBorderAppState
        defer {
            updateFocusCache(nil)
            focusedBorderAppState = original
        }
        let workspace = Workspace.get(byName: name)
        let a = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        let b = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)
        let pid = a.app.pid
        let now = ContinuousClock.now
        focusedBorderAppState.appActivated(pid)
        updateFocusCache(nil)
        updateFocusCache(a)
        _ = b.focusWindow()
        focusedBorderAppState.activatedByAeroSpace(pid, windowId: b.windowId, now: now)
        for ms in [20, 200, 510] {
            let time = now + .milliseconds(ms)
            let sample = focusedBorderAppState.beginFocusSample(now: time)
            focusedBorderAppState.recordFocusSample(sample, pid: pid, windowId: a.windowId)
            updateFocusCache(a, now: time)
            #expect(globalFocus.windowOrNil === (ms < 500 ? b : a))
        }
    }
}

private struct ExternalMonitor: MonitorInfo {
    let monitorAppKitNsScreenScreensId = 2
    let name = "External"
    let displayId = "left"
    let isMain = false
    let rect = Rect(topLeftX: -1920, topLeftY: -200, width: 1920, height: 1080)
    var visibleRect: Rect { rect }
    var height: CGFloat { rect.height }
    var width: CGFloat { rect.width }
}
