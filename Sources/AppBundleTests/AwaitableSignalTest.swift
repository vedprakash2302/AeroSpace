@testable import AppBundle
import Common
import Foundation
import os
import Testing

@MainActor
@Suite
struct AwaitableSignalTest {
    @Test func returnsRightAwayIfDone() async {
        let signal = AwaitableSignal()
        let start = ContinuousClock.now
        await signal.wait(until: { true }, timeout: .seconds(10))
        #expect(ContinuousClock.now - start < .seconds(1))
    }

    @Test func wakesUpOnSignal() async {
        let signal = AwaitableSignal()
        let isDone = OSAllocatedUnfairLock(initialState: false)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            isDone.withLock { $0 = true }
            signal.signal()
        }
        let start = ContinuousClock.now
        await signal.wait(until: { isDone.withLock { $0 } }, timeout: .seconds(10))
        #expect(isDone.withLock { $0 })
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test func keepsWaitingUntilDone() async {
        let signal = AwaitableSignal()
        var checks = 0
        Task.startUnstructured { @MainActor in
            for _ in 0 ..< 3 {
                try? await Task.sleep(for: .milliseconds(10))
                signal.signal()
            }
        }
        await signal.wait(until: {
            checks += 1
            return checks == 4
        }, timeout: .seconds(10))
        assertEquals(checks, 4)
    }

    @Test func signalBetweenTheCheckAndTheWait() async {
        let signal = AwaitableSignal()
        var checks = 0
        let start = ContinuousClock.now
        await signal.wait(until: {
            checks += 1
            if checks == 1 { signal.signal() } // E.g. from another thread, right after the check
            return checks > 1
        }, timeout: .seconds(10))
        assertEquals(checks, 2)
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test func timeout() async {
        let signal = AwaitableSignal()
        let start = ContinuousClock.now
        await signal.wait(until: { false }, timeout: .milliseconds(50))
        let elapsed = ContinuousClock.now - start
        #expect(elapsed >= .milliseconds(50))
        #expect(elapsed < .seconds(5))
    }

    @Test func signalsThatComeMeanwhileDontExtendTheTimeout() async {
        let signal = AwaitableSignal()
        let isWaiting = OSAllocatedUnfairLock(initialState: true)
        DispatchQueue.global().async {
            while isWaiting.withLock({ $0 }) {
                signal.signal()
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        let start = ContinuousClock.now
        await signal.wait(until: { false }, timeout: .milliseconds(100))
        isWaiting.withLock { $0 = false }
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test func cancellation() async {
        let signal = AwaitableSignal()
        let start = ContinuousClock.now
        let task = Task.startUnstructured { @MainActor in
            await signal.wait(until: { false }, timeout: .seconds(10))
        }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await task.value
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test func cancelledBeforeTheWait() async {
        let signal = AwaitableSignal()
        let start = ContinuousClock.now
        let task = Task.startUnstructured { @MainActor in
            await signal.wait(until: { false }, timeout: .seconds(10))
        }
        task.cancel() // The task starts on the main actor once this test suspends
        await task.value
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    /// The deadline can pass before the waiter suspends. It doesn't wait for a signal then
    @Test(.timeLimit(.minutes(1))) func tinyTimeouts() async {
        let signal = AwaitableSignal()
        let start = ContinuousClock.now
        for timeout: Duration in [.zero, .nanoseconds(1), .nanoseconds(100), .microseconds(1), .microseconds(10)] {
            for _ in 0 ..< 2000 {
                await signal.wait(until: { false }, timeout: timeout)
            }
        }
        assertEquals(signal.waiterCount, 0)
        #expect(ContinuousClock.now - start < .seconds(30))
    }

    @Test(.timeLimit(.minutes(1))) func signalsRacingTinyTimeouts() async {
        let signal = AwaitableSignal()
        let isWaiting = OSAllocatedUnfairLock(initialState: true)
        for _ in 0 ..< 2 {
            DispatchQueue.global().async {
                while isWaiting.withLock({ $0 }) {
                    signal.signal()
                }
            }
        }
        let start = ContinuousClock.now
        for timeout: Duration in [.nanoseconds(1), .microseconds(1), .microseconds(10), .microseconds(100)] {
            for _ in 0 ..< 1000 {
                await signal.wait(until: { false }, timeout: timeout)
            }
        }
        isWaiting.withLock { $0 = false }
        assertEquals(signal.waiterCount, 0)
        #expect(ContinuousClock.now - start < .seconds(30))
    }

    @Test(.timeLimit(.minutes(1))) func concurrentWaitersWithTinyTimeouts() async {
        let signal = AwaitableSignal()
        let isWaiting = OSAllocatedUnfairLock(initialState: true)
        DispatchQueue.global().async {
            while isWaiting.withLock({ $0 }) {
                signal.signal()
                Thread.sleep(forTimeInterval: 0.000_01)
            }
        }
        let tasks = (0 ..< 50).map { i in
            Task.startUnstructured { @MainActor in
                for _ in 0 ..< 100 {
                    await signal.wait(until: { false }, timeout: .microseconds(i % 10 + 1))
                }
            }
        }
        for task in tasks {
            await task.value
        }
        isWaiting.withLock { $0 = false }
        assertEquals(signal.waiterCount, 0)
    }
}
