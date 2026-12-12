import Foundation

package enum NuxieRuntimeExecutorError: Error, Equatable, Sendable {
    case closed
}

#if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
/// Swift result delivery over the runtime's CommandQueue-owned native thread.
package final class NuxieRuntimePinnedThreadExecutor: @unchecked Sendable {
    private let native = NuxieNativeExecutor()

    package init() {}

    package func call<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            guard native.submit({
                continuation.resume(with: Result(catching: operation))
            }, abandoned: {
                continuation.resume(throwing: NuxieRuntimeExecutorError.closed)
            }) else {
                continuation.resume(throwing: NuxieRuntimeExecutorError.closed)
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
            box.set(.failure(NuxieRuntimeExecutorError.closed))
            semaphore.signal()
        })
        guard submitted else {
            throw NuxieRuntimeExecutorError.closed
        }
        let waited = semaphore.wait(timeout: .now() + timeout)
        guard waited == .success, let result = box.get() else {
            throw NuxieRuntimeExecutorError.closed
        }
        return try result.get()
    }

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
