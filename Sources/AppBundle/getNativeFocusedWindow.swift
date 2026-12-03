import AppKit
import Common

@MainActor
var appForTests: (any AbstractApp)? = nil

@MainActor
private var focusedApp: (any AbstractApp)? {
    get async throws {
        if isUnitTest {
            return appForTests
        } else {
            check(appForTests == nil)
            return switch NSWorkspace.shared.frontmostApplication {
                case let frontmostApplication?: try await MacApp.getOrRegister(frontmostApplication)
                case nil: nil
            }
        }
    }
}

@MainActor
func getNativeFocusedWindow(_ cm: CancellationMode) async throws -> Window? {
    try await focusedApp?.getFocusedWindow(cm)
}

/// Nil if the app doesn't tell within `timeout`, e.g. it's busy. It isn't waited for then. No `timeout`: waits
@MainActor
func getNativeFocusedWindow(timeout: Duration?) async throws -> MainActorRef<Window?>? {
    guard let timeout else { return MainActorRef(try await getNativeFocusedWindow(.cancellable)) }
    return try await withThrowingTaskGroup(of: MainActorRef<Window?>?.self, returning: MainActorRef<Window?>?.self) { group in
        group.addTask { @Sendable @MainActor in MainActorRef(try await getNativeFocusedWindow(.cancellable)) }
        group.addTask { @Sendable in
            try await Task.sleep(for: timeout)
            return nil
        }
        let first = try await group.next()
        group.cancelAll()
        return first.flatMap { $0 }
    }
}
