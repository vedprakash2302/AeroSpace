import Common
import Foundation
import os

extension Thread {
    @discardableResult
    func runInLoopAsync(
        job: RunLoopJob,
        autoCheckCancelled: Bool = true,
        _ body: @Sendable @escaping (RunLoopJob) -> (),
    ) -> RunLoopJob {
        let action = RunLoopAction(job: job, autoCheckCancelled: autoCheckCancelled, body)
        // Alternative: CFRunLoopPerformBlock + CFRunLoopWakeUp
        action.perform(#selector(action.action), on: self, with: nil, waitUntilDone: false)
        return job
    }

    func runInLoop<T>(
        _ cm: CancellationMode,
        _ body: @Sendable @escaping (RunLoopJob) throws -> T,
    ) async throws -> T { // todo try to convert to typed throws
        try checkCancellation(cm)
        let job = RunLoopJob(cm)
        let continuation = JobContinuation<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                if !continuation.set(cont) { return }
                // It's unsafe to implicitly cancel because cont.resume should be invoked exactly once
                self.runInLoopAsync(job: job, autoCheckCancelled: false) { job in
                    do {
                        try job.checkCancellation()
                        continuation.resume(returning: try body(job))
                    } catch {
                        if cm == .nonCancellable { die() }
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            job.cancel()
            // Don't wait until the thread gets to the job: it can be busy with a slow app for a long time
            if cm == .cancellable { continuation.cancel() }
        }
    }
}

/// Resumed once: by the job, or right away when the task is cancelled
final class JobContinuation<T>: Sendable {
    private enum State: Sendable {
        case waiting
        case suspended(CheckedContinuation<T, any Error>)
        case cancelledEarly
        case resumed
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: .waiting)

    /// A cancellation or timeout may already have resumed the caller while the work was queued.
    /// This only skips unnecessary work; `takeContinuation` still arbitrates racing replies.
    var isAwaitingResult: Bool {
        state.withLock { state in
            if case .suspended = state { return true }
            return false
        }
    }

    /// Returns false if the task was cancelled already. The continuation is resumed then
    func set(_ cont: CheckedContinuation<T, any Error>) -> Bool {
        let isCancelled = state.withLock { state in
            if case .cancelledEarly = state {
                state = .resumed
                return true
            }
            state = .suspended(cont)
            return false
        }
        if isCancelled { cont.resume(throwing: CancellationError()) }
        return !isCancelled
    }

    func resume(returning value: sending T) {
        takeContinuation()?.resume(returning: value)
    }

    func resume(throwing error: any Error) {
        takeContinuation()?.resume(throwing: error)
    }

    func cancel() {
        let cont: CheckedContinuation<T, any Error>? = state.withLock { state in
            switch state {
                case .waiting:
                    state = .cancelledEarly
                    return nil
                case .suspended(let cont):
                    state = .resumed
                    return cont
                case .cancelledEarly, .resumed:
                    return nil
            }
        }
        cont?.resume(throwing: CancellationError())
    }

    private func takeContinuation() -> CheckedContinuation<T, any Error>? {
        state.withLock { state in
            guard case .suspended(let cont) = state else { return nil }
            state = .resumed
            return cont
        }
    }
}

private final class RunLoopAction: NSObject, Sendable {
    private let _action: @Sendable (RunLoopJob) -> ()
    let job: RunLoopJob
    private let autoCheckCancelled: Bool
    private let _refreshSessionEvent: RefreshSessionEvent?
    init(job: RunLoopJob, autoCheckCancelled: Bool, _ action: @escaping @Sendable (RunLoopJob) -> ()) {
        self.job = job
        self.autoCheckCancelled = autoCheckCancelled
        _action = action
        _refreshSessionEvent = refreshSessionEvent
    }
    @objc func action() {
        if autoCheckCancelled && job.isCancelled { return }
        $refreshSessionEvent.withValue(_refreshSessionEvent) {
            _action(job)
        }
    }
}

final class RunLoopJob: Sendable, AeroAny {
    // Alternative 1. In #macos15, it's possible to use `Atomic<Bool>` from `Synchronization` module
    // Alternative 2. https://github.com/apple/swift-atomics/tree/main but I don't want to add one more dependency just for
    //                AtomicBool
    nonisolated(unsafe) private var _isCancelled: Int32 = 0
    var isCancelled: Bool { unsafe _isCancelled == 1 }
    func cancel() {
        if cm == .nonCancellable { return }
        while !isCancelled {
            unsafe OSAtomicCompareAndSwapInt(0, 1, &_isCancelled)
        }
    }

    let cm: CancellationMode
    public init(_ cm: CancellationMode) { self.cm = cm }

    static let cancelled: RunLoopJob = RunLoopJob(.cancellable).also { $0.cancel() }

    func checkCancellation() throws {
        if cm == .cancellable && isCancelled {
            throw CancellationError()
        }
    }
}
