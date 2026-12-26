import AppKit
import Common

enum WindowOrderEvent: Equatable {
    case shown(CGWindowID)
    /// Closed or only hidden. Accessibility tells about neither reliably, and never while the app is busy
    case gone(CGWindowID)
    case frameChanged(CGWindowID)

    /// The event numbers aren't documented
    init?(rawEvent: UInt32, windowId: CGWindowID) {
        switch rawEvent {
            case 815: self = .shown(windowId)
            case 804, 816: self = .gone(windowId)
            case 806, 807: self = .frameChanged(windowId)
            default: return nil
        }
    }

    static let rawEvents: [UInt32] = [804, 806, 807, 815, 816]
}

/// Asks the window server to tell when a window appears, goes away, moves or resizes, without an answer from its app. It's a private API:
/// if macOS drops it, the border falls back to the accessibility notifications
@MainActor
@safe final class WindowOrderObserver {
    static let shared = WindowOrderObserver()

    private typealias NotifyProc = @convention(c) (UInt32, UnsafeMutableRawPointer?, Int, UnsafeMutableRawPointer?, Int32) -> Void
    private typealias ConnectionId = @convention(c) () -> Int32
    private typealias Register = @convention(c) (Int32, NotifyProc, UInt32, UnsafeMutableRawPointer?) -> Int32
    private typealias RequestWindows = @convention(c) (Int32, UnsafePointer<UInt32>, Int32) -> Int32
    private typealias GetBounds = @convention(c) (Int32, UInt32, UnsafeMutablePointer<CGRect>) -> Int32

    private let connection: Int32
    private let requestWindows: RequestWindows?
    private let getBounds: GetBounds?
    private(set) var observedIds: [CGWindowID] = []

    private init() {
        guard !isUnitTest,
              let skyLight = unsafe dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let connectionId = unsafe dlsym(skyLight, "SLSMainConnectionID"),
              let register = unsafe dlsym(skyLight, "SLSRegisterConnectionNotifyProc"),
              let request = unsafe dlsym(skyLight, "SLSRequestNotificationsForWindows")
        else {
            connection = 0
            unsafe requestWindows = nil
            unsafe getBounds = nil
            return
        }
        let connection = unsafe unsafeBitCast(connectionId, to: ConnectionId.self)()
        let registerProc = unsafe unsafeBitCast(register, to: Register.self)
        let isRegistered = WindowOrderEvent.rawEvents.allSatisfy { unsafe registerProc(connection, onWindowServerEvent, $0, nil) == 0 }
        self.connection = connection
        unsafe requestWindows = isRegistered ? unsafeBitCast(request, to: RequestWindows.self) : nil
        unsafe getBounds = isRegistered ? dlsym(skyLight, "SLSGetWindowBounds").map { unsafe unsafeBitCast($0, to: GetBounds.self) } : nil
    }

    /// Takes about a microsecond, unlike `windowServerRect`. Nil if the window's changes aren't reported
    func currentRect(of windowId: CGWindowID) -> Rect? {
        guard let getBounds = unsafe getBounds, observedIds.contains(windowId) else { return nil }
        var bounds = CGRect.zero
        guard unsafe getBounds(connection, windowId, &bounds) == 0, bounds.width > 1, bounds.height > 1 else { return nil }
        return Rect(topLeftX: bounds.minX, topLeftY: bounds.minY, width: bounds.width, height: bounds.height)
    }

    /// Replaces the windows observed before
    func observe(_ ids: [CGWindowID]) {
        guard let requestWindows = unsafe requestWindows, observedIds != ids else { return }
        observedIds = unsafe requestWindows(connection, ids, Int32(ids.count)) == 0 ? ids : []
    }
}

private func onWindowServerEvent(
    _ rawEvent: UInt32,
    _ data: UnsafeMutableRawPointer?,
    _ length: Int,
    _: UnsafeMutableRawPointer?,
    _: Int32,
) {
    guard let data = unsafe data, length >= MemoryLayout<CGWindowID>.size else { return }
    let windowId = unsafe data.loadUnaligned(as: CGWindowID.self)
    guard let event = WindowOrderEvent(rawEvent: rawEvent, windowId: windowId) else { return }
    if Thread.isMainThread {
        MainActor.assumeIsolated { FocusedWindowBorder.shared.onWindowOrderEvent(event) }
    } else {
        Task.startUnstructured { @MainActor in FocusedWindowBorder.shared.onWindowOrderEvent(event) }
    }
}
