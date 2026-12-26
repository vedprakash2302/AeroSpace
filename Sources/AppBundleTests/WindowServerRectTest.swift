@testable import AppBundle
import AppKit
import Common
import Foundation
import os
import Testing

@MainActor
@Suite(.serialized)
struct WindowServerRectTest {
    private let display = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    private let tile = Rect(topLeftX: 28, topLeftY: 46, width: 864, height: 720)

    @Test func matchingTileStillUsesLiveOpacityAndOwner() async throws {
        for (pid, alpha) in [(8, 1.0), (8, 0.0), (9, 1.0)] {
            let live = WindowServerSnapshot(pid: pid_t(pid), rect: tile, isOnScreen: true, alpha: alpha)
            let windows = await readWindowSnapshots([1], expected: tile, displays: [display], describe: { _ in live }, desktop: {
                Issue.record("Matching geometry shouldn't require a desktop scan")
                return []
            })
            let snapshot = try #require(windows?[1])
            let placement = snapshot.placement(for: 8, on: [tile])
            #expect(placement == (pid == 8 && alpha > 0 ? .visible : .unavailable))
        }
    }

    @Test func staleLookupHintCannotConfirmAClosedWindowOrAnOverviewThumbnail() async {
        let moved = WindowServerSnapshot(pid: 8, rect: Rect(topLeftX: 250, topLeftY: 90, width: 550, height: 480), isOnScreen: true, alpha: 1)
        let missing = await readWindowSnapshots([1], expected: tile, displays: [display], describe: { _ in moved }, desktop: { [] })
        #expect(missing?.isEmpty == true)
        let bounds = display
        let overview = await readWindowSnapshots([1], expected: tile, displays: [bounds], describe: { _ in moved }, desktop: {
            [[kCGWindowLayer as String: Int(CGWindowLevelForKey(.dockWindow)), kCGWindowOwnerName as String: "Dock",
              kCGWindowBounds as String: bounds.dictionaryRepresentation]]
        })
        #expect(overview == nil)
    }

    @Test func cancelledBorderReadsSkipTheQueueAndTheDesktopFallback() async {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let expected = tile
        let first = Task { @MainActor in
            await readWindowSnapshots([1], expected: expected, displays: [], describe: { _ in
                signal.yield()
                if release.wait(timeout: .now() + 2) == .timedOut { Issue.record("Cancellation waited on WindowServer") }
                return nil
            }, desktop: {
                Issue.record("A cancelled single-window lookup escalated to a desktop scan")
                return []
            })
        }
        var events = started.makeAsyncIterator()
        await events.next()
        let queued = Task { @MainActor in
            signal.yield()
            return await readWindowSnapshots([2], expected: expected, displays: [], describe: { _ in
                Issue.record("Asked about an obsolete window")
                return nil
            }, desktop: {
                Issue.record("Scanned the desktop for an obsolete window")
                return []
            })
        }
        await events.next()
        queued.cancel()
        first.cancel()
        #expect(await queued.value?.isEmpty == true)
        #expect(await first.value?.isEmpty == true)
        release.signal()
        // Drain the serial queue so the late reply and both cancellation checks have run.
        let next = await readWindowSnapshots([3], expected: nil, displays: [], desktop: { [] })
        #expect(next?.isEmpty == true)
    }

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
