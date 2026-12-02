@testable import AppBundle
import Foundation
import Testing

@MainActor
@Suite
struct RunLoopTest {
    @Test func testCancelledJobDoesNotWaitForBusyThread() async throws {
        let thread = startRunLoopThread()
        defer { thread.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { _ in CFRunLoopStop(CFRunLoopGetCurrent()) } }
        thread.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { _ in Thread.sleep(forTimeInterval: 2) }

        let start = Date()
        let task = Task { @MainActor in try await thread.runInLoop(.cancellable) { _ in 42 } }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(Date().timeIntervalSince(start) < 1)
    }

    @Test func testNonCancellableJobRunsDespiteCancellation() async throws {
        let thread = startRunLoopThread()
        defer { thread.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { _ in CFRunLoopStop(CFRunLoopGetCurrent()) } }
        thread.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { _ in Thread.sleep(forTimeInterval: 0.2) }

        let task = Task { @MainActor in try await thread.runInLoop(.nonCancellable) { _ in 42 } }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        #expect(try await task.value == 42)
    }

    @Test func testJobReturnsItsResult() async throws {
        let thread = startRunLoopThread()
        defer { thread.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { _ in CFRunLoopStop(CFRunLoopGetCurrent()) } }
        #expect(try await thread.runInLoop(.cancellable) { _ in 42 } == 42)
    }
}

private func startRunLoopThread() -> Thread {
    let isRunning = DispatchSemaphore(value: 0)
    let thread = Thread {
        RunLoop.current.add(NSMachPort(), forMode: .default) // CFRunLoopRun returns right away without sources
        isRunning.signal()
        CFRunLoopRun()
    }
    thread.start()
    isRunning.wait()
    return thread
}
