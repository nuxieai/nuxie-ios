import Foundation

package enum NuxExecutorError: Error, Equatable, Sendable {
    case closed
}

#if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
/// Swift result delivery over the runtime's CommandQueue-owned native thread.
package final class NuxPinnedThreadExecutor: @unchecked Sendable {
    private let native = NuxieNativeExecutor()

    package init() {}

    package func call<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            guard native.submit({
                continuation.resume(with: Result(catching: operation))
            }, abandoned: {
                continuation.resume(throwing: NuxExecutorError.closed)
            }) else {
                continuation.resume(throwing: NuxExecutorError.closed)
                return
            }
        }
    }

    package func callThenShutdown<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let value: T
        do {
            value = try await call(operation)
        } catch {
            try? await shutdown()
            throw error
        }
        try await shutdown()
        return value
    }

    package func enqueue(_ operation: @escaping @Sendable () -> Void) {
        _ = native.submit(operation, abandoned: {})
    }

    package func submit(
        _ operation: @escaping @Sendable () -> Void,
        abandoned: @escaping @Sendable () -> Void
    ) -> Bool {
        native.submit(operation, abandoned: abandoned)
    }

    private final class SyncResultBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<Value, Error>?

        func set(_ result: Result<Value, Error>) {
            lock.withLock { value = result }
        }

        func get() -> Result<Value, Error>? {
            lock.withLock { value }
        }
    }

    package enum SyncOrAsyncResult<Value: Sendable>: Sendable {
        case immediate(Value)
        case pending(Task<Value, Error>)
    }

    private final class SyncOrAsyncBox<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<Value, Error>?
        private var continuation: CheckedContinuation<Value, Error>?
        private let semaphore = DispatchSemaphore(value: 0)

        func resolve(_ result: Result<Value, Error>) {
            let pending: CheckedContinuation<Value, Error>? = lock.withLock {
                guard self.result == nil else { return nil }
                self.result = result
                let cont = continuation
                continuation = nil
                return cont
            }
            semaphore.signal()
            pending?.resume(with: result)
        }

        func waitSynchronously(timeout: TimeInterval) -> Result<Value, Error>? {
            let waited = semaphore.wait(timeout: .now() + timeout)
            guard waited == .success else { return nil }
            return lock.withLock { result }
        }

        func awaitResult() async throws -> Value {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<Value, Error>? = lock.withLock {
                    if let result {
                        return result
                    }
                    self.continuation = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        }
    }

    /// Submits `operation` once and waits up to `timeout` synchronously.
    /// If the pinned thread finishes within `timeout`, returns `.immediate`;
    /// otherwise returns `.pending` backed by that same submitted operation so
    /// callers do not queue a duplicate native job.
    package func callSyncOrAsync<T: Sendable>(
        timeout: TimeInterval = 0.05,
        _ operation: @escaping @Sendable () throws -> T
    ) throws -> SyncOrAsyncResult<T> {
        let box = SyncOrAsyncBox<T>()
        let submitted = native.submit({
            box.resolve(Result(catching: operation))
        }, abandoned: {
            box.resolve(.failure(NuxExecutorError.closed))
        })
        guard submitted else {
            throw NuxExecutorError.closed
        }
        if let immediate = box.waitSynchronously(timeout: timeout) {
            return .immediate(try immediate.get())
        }
        return .pending(Task {
            try await box.awaitResult()
        })
    }

    /// Runs `operation` on the pinned runtime thread and waits up to `timeout`
    /// seconds for its result. Intended for synchronous UIKit geometry queries
    /// (`UITextInput`) on the main thread when the pinned thread is idle.
    package func callSync<T: Sendable>(
        timeout: TimeInterval = 0.05,
        _ operation: @escaping @Sendable () throws -> T
    ) throws -> T {
        let box = SyncResultBox<T>()
        let semaphore = DispatchSemaphore(value: 0)
        let submitted = native.submit({
            box.set(Result(catching: operation))
            semaphore.signal()
        }, abandoned: {
            box.set(.failure(NuxExecutorError.closed))
            semaphore.signal()
        })
        guard submitted else {
            throw NuxExecutorError.closed
        }
        let waited = semaphore.wait(timeout: .now() + timeout)
        guard waited == .success, let result = box.get() else {
            throw NuxExecutorError.closed
        }
        return try result.get()
    }

    package var isClosed: Bool { native.isClosed }

    package var queuedJobCountForTesting: Int { native.pendingCount }

    /// Suspends until accepted work and native resources have drained.
    package func shutdown() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            do {
                try native.shutdown { continuation.resume() }
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}
#endif
