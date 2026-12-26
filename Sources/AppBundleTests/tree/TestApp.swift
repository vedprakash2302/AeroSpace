@testable import AppBundle
import Common

final class TestApp: AbstractApp {
    let pid: Int32
    let rawAppBundleId: String?
    let name: String?
    let execPath: String? = nil
    let bundlePath: String? = nil
    @MainActor var isAppHidden: Bool = false
    @MainActor @discardableResult func hideApp() -> Bool {
        isAppHidden = true
        return true
    }
    @MainActor @discardableResult func unhideApp() -> Bool {
        isAppHidden = false
        return true
    }
    @MainActor
    static let shared = TestApp(pid: 0, rawAppBundleId: "bobko.AeroSpace.test-app")
    /// For tests about windows of different apps
    @MainActor
    static let other = TestApp(pid: 1, rawAppBundleId: "bobko.AeroSpace.test-app-2")
    @MainActor
    static let fallback = TestApp(pid: 2, rawAppBundleId: "bobko.AeroSpace.test-app-3")

    private init(pid: Int32, rawAppBundleId: String) {
        self.pid = pid
        self.rawAppBundleId = rawAppBundleId
        self.name = rawAppBundleId
    }

    var _windows: [Window] = []
    var windows: [Window] {
        get { _windows }
        set {
            if let focusedWindow {
                check(newValue.contains(focusedWindow))
            }
            _windows = newValue
        }
    }

    private var _focusedWindow: Window? = nil
    var focusedWindow: Window? {
        get { _focusedWindow }
        set {
            if let window = newValue {
                check(windows.contains(window))
            }
            _focusedWindow = newValue
        }
    }
    @MainActor var beforeFocusReply: (() -> Void)?
    @MainActor func getFocusedWindow(_ cm: CancellationMode) -> Window? {
        let result = _focusedWindow
        beforeFocusReply?()
        return result
    }
}
