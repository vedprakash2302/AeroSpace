@testable import AppBundle
import AppKit
import Common

final class TestWindow: Window, CustomStringConvertible {
    private var _rect: Rect?
    var isMacosFullscreenForTest = false
    var isMacosMinimizedForTest = false
    var nativeStateQueryReturnsNilForTest = false
    var getAxRectCallCount = 0
    @MainActor var beforeRectReply: (() async -> Void)?
    @MainActor var beforeSizeReply: (() async -> Void)?
    var getMacosWindowNativeStateCallCount = 0
    var requestedNativeMinimized: Bool? = nil
    var titleForTests: String? = nil
    /// Like an app that keeps its window at least this big
    var minSizeForTests: CGSize? = nil
    var maxSizeForTests: CGSize? = nil

    @MainActor
    private init(_ id: OpaqueWindowId, _ parent: NonLeafTreeNodeObject, _ adaptiveWeight: CGFloat, _ rect: Rect?, _ app: TestApp) {
        _rect = rect
        super.init(id: id, app, lastFloatingSize: nil, parent: parent, adaptiveWeight: adaptiveWeight, index: INDEX_BIND_LAST)
    }

    @discardableResult
    @MainActor
    static func new(
        id: OpaqueWindowId,
        parent: NonLeafTreeNodeObject,
        adaptiveWeight: CGFloat = 1,
        rect: Rect? = nil,
        app: TestApp = .shared,
    ) -> TestWindow {
        let wi = TestWindow(id, parent, adaptiveWeight, rect, app)
        app._windows.append(wi)
        return wi
    }

    nonisolated var description: String { "TestWindow(\(windowId))" }

    @MainActor
    override func nativeFocus() {
        let app = app as! TestApp
        appForTests = app
        app.focusedWindow = self
    }

    @MainActor
    override func setNativeMinimized(_ value: Bool) {
        requestedNativeMinimized = value
    }

    override func closeAxWindow() {
        unbindFromParent()
    }

    override func getTitle(_ cm: CancellationMode) async throws -> String { titleForTests ?? description }

    @MainActor override func getAxRect(_ cm: CancellationMode) async throws -> Rect? { // todo change to not Optional
        getAxRectCallCount += 1
        let rect = _rect
        await beforeRectReply?()
        return rect
    }

    @MainActor override func getAxSize(_ cm: CancellationMode) async throws -> CGSize? {
        let size = _rect?.size
        await beforeSizeReply?()
        return size
    }

    override func setAxFrame(_ topLeft: Point?, _ size: CGSize?) {
        let old = _rect ?? Rect(topLeftX: 0, topLeftY: 0, width: 0, height: 0)
        let topLeft = topLeft ?? old.topLeftCorner
        let size = size ?? CGSize(width: old.width, height: old.height)
        let minSize = minSizeForTests ?? .zero
        let maxSize = maxSizeForTests ?? CGSize(width: CGFloat.infinity, height: CGFloat.infinity)
        _rect = Rect(
            topLeftX: topLeft.x,
            topLeftY: topLeft.y,
            width: min(max(size.width, minSize.width), maxSize.width),
            height: min(max(size.height, minSize.height), maxSize.height),
        )
    }

    override func isMacosFullscreen(_ cm: CancellationMode) async throws -> Bool { isMacosFullscreenForTest }
    override func isMacosMinimized(_ cm: CancellationMode) async throws -> Bool { isMacosMinimizedForTest }
    override func getMacosWindowNativeState(_ cm: CancellationMode) async throws -> MacosWindowNativeState? {
        getMacosWindowNativeStateCallCount += 1
        if nativeStateQueryReturnsNilForTest { return nil }
        return try await super.getMacosWindowNativeState(cm)
    }
}

extension OpaqueWindowId: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: UInt64) { self.init(value) }
}
