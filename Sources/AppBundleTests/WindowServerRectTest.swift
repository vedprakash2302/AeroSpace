@testable import AppBundle
import Common
import Foundation
import os
import Testing

@MainActor
@Suite(.serialized)
struct WindowServerRectTest {
    @Test func nothingToAskFor() async throws {
        let asked = OSAllocatedUnfairLock(initialState: false)
        let rects = try await fetchWindowServerRectsAsync([], .cancellable) { _ in
            asked.withLock { $0 = true }
            return [:]
        }
        assertTrue(rects.isEmpty)
        assertFalse(asked.withLock { $0 })
    }

    @Test func answerOfTheWindowServer() async throws {
        let rects = try await fetchWindowServerRectsAsync([1, 2], .cancellable) { ids in
            ids.associate(with: { Rect(topLeftX: CGFloat($0), topLeftY: 0, width: 100, height: 100) })
        }
        assertEquals(rects[1]?.topLeftX, 1)
        assertEquals(rects[2]?.topLeftX, 2)
    }

    @Test func cancelledTaskDoesNotWaitForTheWindowServer() async throws {
        let answer = DispatchSemaphore(value: 0)
        let start = Date()
        let task = Task { @MainActor in
            try await fetchWindowServerRectsAsync([1], .cancellable) { _ in
                answer.wait()
                return [:]
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(Date().timeIntervalSince(start) < 1)
        answer.signal()
    }

    @Test func windowServerIsNotAskedOnceCancelled() async throws {
        let answer = DispatchSemaphore(value: 0)
        // Keeps the queue busy
        let busy = Task { @MainActor in
            try await fetchWindowServerRectsAsync([1], .nonCancellable) { _ in
                answer.wait()
                return [:]
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        let asked = OSAllocatedUnfairLock(initialState: false)
        let task = Task { @MainActor in
            try await fetchWindowServerRectsAsync([2], .cancellable) { _ in
                asked.withLock { $0 = true }
                return [:]
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        answer.signal()
        _ = try await busy.value
        // The queue got to the cancelled request meanwhile
        _ = try await fetchWindowServerRectsAsync([3], .nonCancellable) { _ in [:] }
        assertFalse(asked.withLock { $0 })
    }

    @Test func alreadyCancelledTaskDoesNotAsk() async throws {
        let asked = OSAllocatedUnfairLock(initialState: false)
        let task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(10)) // Until cancelled
            return try await fetchWindowServerRectsAsync([1], .cancellable) { _ in
                asked.withLock { $0 = true }
                return [:]
            }
        }
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        assertFalse(asked.withLock { $0 })
    }

    @Test func nonCancellableFetchWaitsForTheAnswer() async throws {
        let answer = DispatchSemaphore(value: 0)
        let task = Task { @MainActor in
            try await fetchWindowServerRectsAsync([1], .nonCancellable) { _ in
                answer.wait()
                return [1: Rect(topLeftX: 28, topLeftY: 46, width: 100, height: 100)]
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        task.cancel()
        answer.signal()
        assertEquals(try await task.value[1]?.topLeftX, 28)
    }

    @Test func fetchKnownWindowIdsReturnsMatchesAndCancelsPromptly() async throws {
        assertTrue(try await fetchWindowServerKnownWindowIdsAsync([], ownerPid: 1, .cancellable) { _, _ in [1] }.isEmpty)

        let known = try await fetchWindowServerKnownWindowIdsAsync([10, 20, 30], ownerPid: 42, .cancellable) { ids, pid in
            assertEquals(pid, 42)
            return Set(ids.filter { $0 != 20 })
        }
        assertEquals(known, [10, 30])

        let answer = DispatchSemaphore(value: 0)
        let start = Date()
        let task = Task { @MainActor in
            try await fetchWindowServerKnownWindowIdsAsync([10], ownerPid: 42, .cancellable) { _, _ in
                answer.wait()
                return [10]
            }
        }
        try await Task.sleep(for: .milliseconds(30))
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(Date().timeIntervalSince(start) < 1)
        answer.signal()
    }
}
