import AppKit
import Common

private struct MonitorInfoImpl {
    let monitorAppKitNsScreenScreensId: Int
    let name: String
    let displayId: String
    let rect: Rect
    let visibleRect: Rect
    let isMain: Bool
}

extension MonitorInfoImpl: MonitorInfo {
    var height: CGFloat { rect.height }
    var width: CGFloat { rect.width }
}

/// Use it instead of NSScreen because it can be mocked in tests
protocol MonitorInfo: AeroAny {
    /// The index in NSScreen.screens array. 1-based index
    var monitorAppKitNsScreenScreensId: Int { get }
    var name: String { get }
    /// Stable identifier of the physical display (survives reconnects and rearrangements)
    var displayId: String { get }
    var rect: Rect { get }
    var visibleRect: Rect { get }
    var width: CGFloat { get }
    var height: CGFloat { get }
    var isMain: Bool { get }
}

final class LazyMonitorInfo: MonitorInfo {
    private let screen: NSScreen
    let monitorAppKitNsScreenScreensId: Int
    let name: String
    let displayId: String
    let width: CGFloat
    let height: CGFloat
    let isMain: Bool
    private var _rect: Rect?
    private var _visibleRect: Rect?

    init(monitorAppKitNsScreenScreensId: Int, isMain: Bool, _ screen: NSScreen) {
        self.monitorAppKitNsScreenScreensId = monitorAppKitNsScreenScreensId
        self.name = screen.localizedName
        self.displayId = screen.stableDisplayId
        self.width = screen.frame.width // Don't call rect because it would cause recursion during mainMonitor init
        self.height = screen.frame.height // Don't call rect because it would cause recursion during mainMonitor init
        self.screen = screen
        self.isMain = isMain
    }

    var rect: Rect {
        _rect ?? screen.rect.also { _rect = $0 }
    }

    var visibleRect: Rect {
        _visibleRect ?? screen.visibleRect.also { _visibleRect = $0 }
    }
}

// Note to myself: Don't use NSScreen.main, it's garbage
// 1. The name is misleading, it's supposed to be called "focusedScreen"
// 2. It's inaccurate because NSScreen.main doesn't work correctly from NSWorkspace.didActivateApplicationNotification &
//    kAXFocusedWindowChangedNotification callbacks.
extension NSScreen {
    fileprivate func toMonitorInfo(monitorAppKitNsScreenScreensId: Int) -> MonitorInfo {
        MonitorInfoImpl(
            monitorAppKitNsScreenScreensId: monitorAppKitNsScreenScreensId,
            name: localizedName,
            displayId: stableDisplayId,
            rect: rect,
            visibleRect: visibleRect,
            isMain: isMainScreen,
        )
    }

    /// Display UUID. Unlike CGDirectDisplayID and the index in NSScreen.screens, it doesn't change when the display is
    /// reconnected
    fileprivate var stableDisplayId: String {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return "name:\(localizedName)"
        }
        let cgDisplayId = CGDirectDisplayID(number.uint32Value)
        guard let uuid = unsafe CGDisplayCreateUUIDFromDisplayID(cgDisplayId)?.takeRetainedValue() else {
            return "cg:\(cgDisplayId)"
        }
        return CFUUIDCreateString(nil, uuid) as String
    }

    fileprivate var isMainScreen: Bool {
        frame.minX == 0 && frame.minY == 0
    }

    /// The property is a replacement for Apple's crazy ``frame``
    ///
    /// - For ``MacWindow.topLeftCorner``, (0, 0) is main screen top left corner, and positive y-axis goes down.
    /// - For ``frame``, (0, 0) is main screen bottom left corner, and positive y-axis goes up (which is crazy).
    ///
    /// The property "normalizes" ``frame``
    fileprivate var rect: Rect { frame.withYAxisFlipped }

    /// Same as ``rect`` but for ``visibleFrame``
    fileprivate var visibleRect: Rect { visibleFrame.withYAxisFlipped }
}

private let testMonitorInfoRect = Rect(topLeftX: 0, topLeftY: 0, width: 1920, height: 1080)
private let testMonitorInfo = MonitorInfoImpl(
    monitorAppKitNsScreenScreensId: 1,
    name: "Test Monitor",
    displayId: "test-monitor",
    rect: testMonitorInfoRect,
    visibleRect: testMonitorInfoRect,
    isMain: true,
)

var mainMonitorInfo: MonitorInfo {
    if isUnitTest { return testMonitorInfo }
    if Thread.isMainThread, let main = unsafe monitorInfosCache.get(now: ProcessInfo.processInfo.systemUptime)?.first(where: \.isMain) {
        return main
    }
    let screens = NSScreen.screens
    // Fallback: If main screen can't be found (e.g., during display reconfiguration),
    // return screens.first or testMonitor to avoid crash
    let screen = screens.withIndex.singleOrNil(where: \.value.isMainScreen) ?? screens.first.map { (0, $0) }
    guard let screen else { return testMonitorInfo }
    return LazyMonitorInfo(monitorAppKitNsScreenScreensId: screen.index + 1, isMain: true, screen.value)
}

var globalUnsortedMonitorInfos: [MonitorInfo] {
    if isUnitTest { return [testMonitorInfo] }
    guard Thread.isMainThread else { return currentMonitorInfos() }
    let now = ProcessInfo.processInfo.systemUptime
    if let cached = unsafe monitorInfosCache.get(now: now) { return cached }
    let monitors = currentMonitorInfos()
    unsafe monitorInfosCache.set(monitors, now: now)
    return monitors
}

/// The displays changed, or the user switched back in. Called on the main thread
func invalidateMonitorInfosCache() {
    unsafe monitorInfosCache.invalidate()
}

/// Asking NSScreen is slow, and a refresh session asks for the monitors dozens of times, across many main queue jobs. So
/// on the main thread, the answer is kept for a few seconds, or until macOS tells that the displays changed or the user
/// switched back in. See: invalidateMonitorInfosCache. Only accessed on the main thread
nonisolated(unsafe) private var monitorInfosCache = TimedCache<[MonitorInfo]>(ttl: 5.0)

/// A value that is fresh for `ttl` seconds of `now`, a monotonic time, e.g. ProcessInfo.systemUptime
struct TimedCache<Value> {
    let ttl: TimeInterval
    private var value: Value? = nil
    private var storedAt: TimeInterval = -.infinity

    init(ttl: TimeInterval) {
        self.ttl = ttl
    }

    func get(now: TimeInterval) -> Value? {
        // A clock that went back, e.g. in tests, doesn't make it fresh
        now >= storedAt && now - storedAt < ttl ? value : nil
    }

    mutating func set(_ value: Value, now: TimeInterval) {
        self.value = value
        storedAt = now
    }

    mutating func invalidate() {
        value = nil
    }
}

private func currentMonitorInfos() -> [MonitorInfo] {
    NSScreen.screens.enumerated().map { $0.element.toMonitorInfo(monitorAppKitNsScreenScreensId: $0.offset + 1) }
}

var globalSortedMonitorInfos: [MonitorInfo] {
    globalUnsortedMonitorInfos.sortedBy([\.rect.minX, \.rect.minY])
}
