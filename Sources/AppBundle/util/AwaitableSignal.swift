import Common
import Foundation
import os

/// Wakes up the tasks that wait for it whenever it's signalled. Unlike ``AwaitableOneTimeBroadcastLatch``, it's signalled
/// any number of times, from any thread
final class AwaitableSignal: Sendable {
    private enum Waiter: Sendable {
        /// Registered, but yet to suspend
        case pending
        case waiting(CheckedContinuation<(), Never>)
        /// Woken up before it suspended, or after. It doesn't suspend then
        case resumed
    }

    private struct State: Sendable {
        var signalCount: UInt64 = 0
        var nextWaiterId: UInt64 = 0
        var waiters: [UInt64: Waiter] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// The waiters that are yet to return
    var waiterCount: Int { state.withLock(\.waiters.count) }

    func signal() {
        let continuations = state.withLock { state in
            state.signalCount &+= 1
            var result: [CheckedContinuation<(), Never>] = []
            for (id, waiter) in state.waiters {
                if case .waiting(let cont) = waiter { result.append(cont) }
                state.waiters[id] = .resumed
            }
            return result
        }
        for cont in continuations {
            cont.resume()
        }
    }

    /// Returns once `isDone`, which is checked again every time the signal comes, but not later than after `timeout`, or
    /// once the task is cancelled
    @MainActor func wait(until isDone: () -> Bool, timeout: Duration) async {
        let deadline = ContinuousClock.now + timeout
        while true {
            // Taken before the check: a signal that comes between the check and the suspension isn't missed
            let signalCount = state.withLock(\.signalCount)
            if isDone() || Task.isCancelled || ContinuousClock.now >= deadline { return }
            await waitForSignal(after: signalCount, deadline: deadline)
        }
    }

    @MainActor private func waitForSignal(after signalCount: UInt64, deadline: ContinuousClock.Instant) async {
        // Registered before the timer and the cancellation handler, so that a wake-up that comes before the suspension
        // isn't lost
        let id = state.withLock { state in
            let id = state.nextWaiterId
            state.nextWaiterId &+= 1
            state.waiters[id] = .pending
            return id
        }
        defer { _ = state.withLock { $0.waiters.removeValue(forKey: id) } }
        let timer = Task.startUnstructured { [self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            resume(id)
        }
        defer { timer.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<(), Never>) in
                let isWoken = state.withLock { state in
                    guard case .pending = state.waiters[id], state.signalCount == signalCount, !Task.isCancelled else {
                        state.waiters.removeValue(forKey: id)
                        return true
                    }
                    state.waiters[id] = .waiting(cont)
                    return false
                }
                if isWoken { cont.resume() }
            }
        } onCancel: {
            resume(id)
        }
    }

    /// Does nothing if the waiter is resumed already
    private func resume(_ id: UInt64) {
        let cont: CheckedContinuation<(), Never>? = state.withLock { state in
            switch state.waiters[id] {
                case .pending:
                    state.waiters[id] = .resumed
                    return nil
                case .waiting(let cont):
                    state.waiters[id] = .resumed
                    return cont
                case .resumed, nil:
                    return nil
            }
        }
        cont?.resume()
    }
}
