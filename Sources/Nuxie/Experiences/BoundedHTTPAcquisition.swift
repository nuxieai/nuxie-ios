import CryptoKit
import Foundation

enum BoundedHTTPAcquisitionError: Error, Equatable {
    case httpStatus(Int)
    case declaredValueExceedsLimit(actual: Int, limit: Int)
    case valueExceedsLimit(actual: Int, limit: Int)
}

struct BoundedHTTPTransportError: Error {
    let underlyingError: Error
    let receivedByteCount: Int
}

struct BoundedHTTPDownload {
    let temporaryURL: URL
    let byteCount: Int
    let sha256: String
}

/// Thread-safe handle allowing callers (such as `PrimerFiles`) to boost an
/// active or about-to-start `URLSessionTask`'s priority in place (for example
/// on `P2 -> P0/P1` promotion) without cancelling or restarting the transfer.
package final class BoundedHTTPDownloadPriorityHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var currentPriority: Float
    private weak var task: URLSessionTask?

    package init(initialPriority: Float = URLSessionTask.defaultPriority) {
        self.currentPriority = Self.clamped(initialPriority)
    }

    func attach(_ task: URLSessionTask) {
        let priority: Float = lock.withLock {
            self.task = task
            return currentPriority
        }
        task.priority = priority
    }

    /// Monotonically boosts the transfer priority without ever downgrading.
    package func promote(to priority: Float) {
        let clamped = Self.clamped(priority)
        let target: URLSessionTask? = lock.withLock {
            guard clamped > currentPriority else { return nil }
            currentPriority = clamped
            return task
        }
        target?.priority = clamped
    }

    package var priority: Float {
        lock.withLock { currentPriority }
    }

    private static func clamped(_ value: Float) -> Float {
        guard value.isFinite else { return URLSessionTask.defaultPriority }
        return min(max(value, URLSessionTask.lowPriority), URLSessionTask.highPriority)
    }
}

final class BoundedHTTPRedirectDelegate: NSObject, URLSessionTaskDelegate,
    @unchecked Sendable
{
    let validator: @Sendable (URL) -> Bool
    init(validator: @escaping @Sendable (URL) -> Bool) { self.validator = validator }

    static func validatedRedirectRequest(
        _ request: URLRequest,
        validator: @Sendable (URL) -> Bool
    ) -> URLRequest? {
        guard request.url.map(validator) == true else {
            return nil
        }
        var nextRequest = request
        if #available(iOS 15.0, macOS 12.0, *),
           nextRequest.url?.scheme?.lowercased() == "https" {
            nextRequest.assumesHTTP3Capable = true
        }
        return nextRequest
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(Self.validatedRedirectRequest(request, validator: validator))
    }
}

/// Streams incoming `URLSessionDataTask` chunks onto a dedicated serial background
/// writer queue (with bounded backpressure) while computing `CryptoKit.SHA256`
/// inline — never performing disk I/O or hashing on the caller's `URLSession`
/// delegate queue (including `URLSession.shared`), avoiding post-download disk
/// re-reads, and reusing the caller's connection pool (HTTP/3 QUIC / HTTP/2).
private struct ResponseDispositionBox: @unchecked Sendable {
    let handler: (URLSession.ResponseDisposition) -> Void
}

private class BoundedHTTPStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    private static let highWaterBytes = 512 * 1_024
    private static let lowWaterBytes = 128 * 1_024

    private let lock = NSLock()
    private let writeQueue = DispatchQueue(
        label: "com.nuxie.bounded-http.writer",
        qos: .userInitiated
    )
    private let maximumBytes: Int
    private let temporaryDirectory: URL
    private let responseValidator: (@Sendable (URLResponse) throws -> Void)?

    // State protected by `lock`.
    private weak var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<BoundedHTTPDownload, Error>?
    private var hasStarted = false
    private var cancelled = false
    private var receivedResponse = false
    private var receivedByteCount = 0
    private var failure: Error?
    private var pendingChunks: [Data] = []
    private var pendingHead = 0
    private var pendingBytes = 0
    private var writerScheduled = false
    private var taskSuspendedForBackpressure = false
    private var completionArrived = false
    private var completionError: Error?

    // State owned exclusively by `writeQueue` (never touched on `URLSession` delegate queue).
    private var temporaryURL: URL?
    private var fileHandle: FileHandle?
    private var hasher = SHA256()
    private var writtenByteCount = 0

    init(
        maximumBytes: Int,
        temporaryDirectory: URL,
        responseValidator: (@Sendable (URLResponse) throws -> Void)?
    ) {
        self.maximumBytes = maximumBytes
        self.temporaryDirectory = temporaryDirectory
        self.responseValidator = responseValidator
        super.init()
    }

    func start(
        task: URLSessionDataTask,
        continuation: CheckedContinuation<BoundedHTTPDownload, Error>
    ) {
        let shouldResume: Bool = lock.withLock {
            self.task = task
            self.continuation = continuation
            if cancelled {
                self.continuation = nil
                return false
            }
            hasStarted = true
            return true
        }
        if shouldResume {
            task.resume()
            // Re-check cancellation after `resume()` so a cancel racing between
            // `hasStarted = true` and `task.resume()` always reaches URLSession.
            let cancelledWhileStarting = lock.withLock { cancelled }
            if cancelledWhileStarting {
                task.cancel()
            }
        } else {
            task.cancel()
            continuation.resume(throwing: CancellationError())
        }
    }

    func cancel() {
        let taskToCancel: URLSessionDataTask? = lock.withLock {
            cancelled = true
            pendingChunks.removeAll(keepingCapacity: false)
            pendingHead = 0
            pendingBytes = 0
            let target = hasStarted ? task : nil
            if taskSuspendedForBackpressure {
                taskSuspendedForBackpressure = false
                target?.resume()
            }
            return target
        }
        taskToCancel?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let shouldProceed: Bool = lock.withLock {
            !cancelled && failure == nil && continuation != nil
        }
        guard shouldProceed else {
            completionHandler(.cancel)
            return
        }

        if let responseValidator {
            do {
                try responseValidator(response)
            } catch {
                recordFailure(error)
                completionHandler(.cancel)
                return
            }
        }

        if let httpResponse = response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            recordFailure(BoundedHTTPAcquisitionError.httpStatus(httpResponse.statusCode))
            completionHandler(.cancel)
            return
        }

        let declaredBytes = response.expectedContentLength
        if declaredBytes != NSURLSessionTransferSizeUnknown,
           declaredBytes > Int64(maximumBytes) {
            recordFailure(
                BoundedHTTPAcquisitionError.declaredValueExceedsLimit(
                    actual: BoundedHTTPAcquisition.boundedInt(declaredBytes),
                    limit: maximumBytes
                )
            )
            completionHandler(.cancel)
            return
        }

        let alreadyPreparedOrAborted: Bool? = lock.withLock {
            if cancelled || failure != nil || continuation == nil {
                return false
            }
            if receivedResponse {
                return true
            }
            return nil
        }
        if let alreadyPreparedOrAborted {
            completionHandler(alreadyPreparedOrAborted ? .allow : .cancel)
            return
        }

        // Perform temp directory/file creation on `writeQueue` rather than the
        // shared URLSession delegate queue. `URLSessionDataDelegate`'s response
        // disposition completion handler is documented as safe to invoke from
        // any queue, though Foundation's ObjC header omits `@Sendable`.
        let dispositionBox = ResponseDispositionBox(handler: completionHandler)
        writeQueue.async { [self] in
            let stillActive: Bool = lock.withLock {
                !cancelled && failure == nil && continuation != nil
            }
            guard stillActive else {
                dispositionBox.handler(.cancel)
                return
            }

            let createdURL: URL
            let createdHandle: FileHandle
            do {
                try FileManager.default.createDirectory(
                    at: temporaryDirectory,
                    withIntermediateDirectories: true
                )
                let url = temporaryDirectory
                    .appendingPathComponent("nuxie-http-\(UUID().uuidString).tmp")
                guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                do {
                    createdHandle = try FileHandle(forWritingTo: url)
                    createdURL = url
                } catch {
                    try? FileManager.default.removeItem(at: url)
                    throw error
                }
            } catch {
                recordFailure(error)
                dispositionBox.handler(.cancel)
                return
            }

            let accepted: Bool = lock.withLock {
                guard !cancelled, failure == nil, continuation != nil else {
                    return false
                }
                receivedResponse = true
                return true
            }
            guard accepted else {
                try? createdHandle.close()
                try? FileManager.default.removeItem(at: createdURL)
                dispositionBox.handler(.cancel)
                return
            }

            temporaryURL = createdURL
            fileHandle = createdHandle
            dispositionBox.handler(.allow)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        guard !data.isEmpty else { return }
        var shouldCancel = false
        var shouldScheduleDrain = false

        lock.lock()
        if cancelled {
            shouldCancel = true
            if taskSuspendedForBackpressure {
                taskSuspendedForBackpressure = false
                dataTask.resume()
            }
        } else if failure == nil, continuation != nil, receivedResponse {
            let (nextByteCount, overflowed) = receivedByteCount.addingReportingOverflow(data.count)
            if overflowed || nextByteCount > maximumBytes {
                failure = BoundedHTTPAcquisitionError.valueExceedsLimit(
                    actual: overflowed ? Int.max : nextByteCount,
                    limit: maximumBytes
                )
                pendingChunks.removeAll(keepingCapacity: false)
                pendingHead = 0
                pendingBytes = 0
                if taskSuspendedForBackpressure {
                    taskSuspendedForBackpressure = false
                    dataTask.resume()
                }
                shouldCancel = true
            } else {
                receivedByteCount = nextByteCount
                pendingChunks.append(data)
                pendingBytes += data.count
                if pendingBytes >= Self.highWaterBytes, !taskSuspendedForBackpressure {
                    taskSuspendedForBackpressure = true
                    dataTask.suspend()
                }
                if !writerScheduled {
                    writerScheduled = true
                    shouldScheduleDrain = true
                }
            }
        }
        lock.unlock()

        if shouldCancel {
            dataTask.cancel()
            return
        }
        if shouldScheduleDrain {
            writeQueue.async { [self] in
                self.drainWriteQueue()
            }
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        let shouldDispatchFinalize: Bool = lock.withLock {
            completionArrived = true
            completionError = error
            return !writerScheduled
        }
        if shouldDispatchFinalize {
            writeQueue.async { [self] in
                self.finalizeOnWriteQueue()
            }
        }
    }

    private func drainWriteQueue() {
        while true {
            var nextChunk: Data?
            var shouldFinalize = false

            lock.lock()
            if cancelled || failure != nil {
                pendingChunks.removeAll(keepingCapacity: false)
                pendingHead = 0
                pendingBytes = 0
                if taskSuspendedForBackpressure {
                    taskSuspendedForBackpressure = false
                    task?.resume()
                }
                writerScheduled = false
                shouldFinalize = completionArrived
            } else if pendingHead < pendingChunks.count {
                let chunk = pendingChunks[pendingHead]
                pendingChunks[pendingHead] = Data()
                pendingHead += 1
                if pendingHead >= 32, pendingHead * 2 >= pendingChunks.count {
                    pendingChunks.removeFirst(pendingHead)
                    pendingHead = 0
                }
                pendingBytes -= chunk.count
                if taskSuspendedForBackpressure, pendingBytes <= Self.lowWaterBytes {
                    taskSuspendedForBackpressure = false
                    task?.resume()
                }
                nextChunk = chunk
            } else {
                pendingChunks.removeAll(keepingCapacity: false)
                pendingHead = 0
                pendingBytes = 0
                writerScheduled = false
                shouldFinalize = completionArrived
            }
            lock.unlock()

            guard let chunk = nextChunk else {
                if shouldFinalize {
                    finalizeOnWriteQueue()
                }
                return
            }

            guard let handle = fileHandle else {
                continue
            }

            do {
                try handle.write(contentsOf: chunk)
                hasher.update(data: chunk)
                writtenByteCount += chunk.count
            } catch {
                closeAndRemoveTempFileOnWriteQueue()
                let taskToCancel: URLSessionDataTask? = lock.withLock {
                    if failure == nil {
                        failure = BoundedHTTPTransportError(
                            underlyingError: error,
                            receivedByteCount: writtenByteCount
                        )
                    }
                    pendingChunks.removeAll(keepingCapacity: false)
                    pendingHead = 0
                    pendingBytes = 0
                    let target = task
                    if taskSuspendedForBackpressure {
                        taskSuspendedForBackpressure = false
                        target?.resume()
                    }
                    return target
                }
                taskToCancel?.cancel()
            }
        }
    }

    private func finalizeOnWriteQueue() {
        lock.lock()
        guard let continuation = self.continuation else {
            lock.unlock()
            closeAndRemoveTempFileOnWriteQueue()
            return
        }
        self.continuation = nil
        self.task = nil
        let wasCancelled = cancelled
        let recordedFailure = failure
        let transportError = completionError
        let didReceiveResponse = receivedResponse
        let expectedBytes = receivedByteCount
        pendingChunks.removeAll(keepingCapacity: false)
        pendingHead = 0
        pendingBytes = 0
        taskSuspendedForBackpressure = false
        lock.unlock()

        if wasCancelled {
            closeAndRemoveTempFileOnWriteQueue()
            continuation.resume(throwing: CancellationError())
            return
        }

        if let recordedFailure {
            closeAndRemoveTempFileOnWriteQueue()
            continuation.resume(throwing: recordedFailure)
            return
        }

        if let transportError {
            closeAndRemoveTempFileOnWriteQueue()
            continuation.resume(
                throwing: BoundedHTTPTransportError(
                    underlyingError: transportError,
                    receivedByteCount: writtenByteCount
                )
            )
            return
        }

        guard didReceiveResponse,
              let tempURL = temporaryURL,
              let handle = fileHandle,
              writtenByteCount == expectedBytes else {
            closeAndRemoveTempFileOnWriteQueue()
            continuation.resume(
                throwing: BoundedHTTPTransportError(
                    underlyingError: URLError(.badServerResponse),
                    receivedByteCount: writtenByteCount
                )
            )
            return
        }

        let finalDigest = hasher.finalize()
        fileHandle = nil
        temporaryURL = nil

        do {
            try handle.close()
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            continuation.resume(
                throwing: BoundedHTTPTransportError(
                    underlyingError: error,
                    receivedByteCount: writtenByteCount
                )
            )
            return
        }

        continuation.resume(
            returning: BoundedHTTPDownload(
                temporaryURL: tempURL,
                byteCount: writtenByteCount,
                sha256: Self.hexString(finalDigest)
            )
        )
    }

    fileprivate func recordFailure(_ error: Error) {
        lock.withLock {
            if failure == nil {
                failure = error
            }
        }
    }

    private func closeAndRemoveTempFileOnWriteQueue() {
        if let handle = fileHandle {
            fileHandle = nil
            try? handle.close()
        }
        if let url = temporaryURL {
            temporaryURL = nil
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func hexString(_ digest: SHA256.Digest) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(SHA256.byteCount * 2)
        for byte in digest {
            bytes.append(hexDigits[Int(byte >> 4)])
            bytes.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

private final class BoundedHTTPRedirectStreamDelegate: BoundedHTTPStreamDelegate, @unchecked Sendable {
    private let redirectValidator: @Sendable (URL) -> Bool

    init(
        maximumBytes: Int,
        temporaryDirectory: URL,
        responseValidator: (@Sendable (URLResponse) throws -> Void)?,
        redirectValidator: @escaping @Sendable (URL) -> Bool
    ) {
        self.redirectValidator = redirectValidator
        super.init(
            maximumBytes: maximumBytes,
            temporaryDirectory: temporaryDirectory,
            responseValidator: responseValidator
        )
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let allowed = BoundedHTTPRedirectDelegate.validatedRedirectRequest(
            request,
            validator: redirectValidator
        ) {
            completionHandler(allowed)
            return
        }
        recordFailure(BoundedHTTPAcquisitionError.httpStatus(response.statusCode))
        task.cancel()
        completionHandler(nil)
    }
}

/// Streams bytes through the caller's exact URL session into a bounded temporary file
/// while computing `CryptoKit.SHA256` inline.
enum BoundedHTTPAcquisition {
    static func download(
        from url: URL,
        using urlSession: URLSession,
        maximumBytes: Int,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        allowsConstrainedNetworkAccess: Bool = true,
        priorityHandle: BoundedHTTPDownloadPriorityHandle? = nil,
        responseValidator: (@Sendable (URLResponse) throws -> Void)? = nil,
        redirectValidator: (@Sendable (URL) -> Bool)? = nil
    ) async throws -> BoundedHTTPDownload {
        precondition(maximumBytes >= 0)
        try Task.checkCancellation()

        var request = URLRequest(url: url)
        request.allowsConstrainedNetworkAccess = allowsConstrainedNetworkAccess
        if #available(iOS 15.0, macOS 12.0, *), url.scheme?.lowercased() == "https" {
            request.assumesHTTP3Capable = true
        }

        let delegate: BoundedHTTPStreamDelegate
        if let redirectValidator {
            delegate = BoundedHTTPRedirectStreamDelegate(
                maximumBytes: maximumBytes,
                temporaryDirectory: temporaryDirectory,
                responseValidator: responseValidator,
                redirectValidator: redirectValidator
            )
        } else {
            delegate = BoundedHTTPStreamDelegate(
                maximumBytes: maximumBytes,
                temporaryDirectory: temporaryDirectory,
                responseValidator: responseValidator
            )
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let dataTask = urlSession.dataTask(with: request)
                if #available(iOS 15.0, macOS 12.0, *) {
                    dataTask.delegate = delegate
                }
                priorityHandle?.attach(dataTask)
                delegate.start(task: dataTask, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    fileprivate static func boundedInt(_ value: Int64) -> Int {
        value <= Int64(Int.max) ? Int(value) : Int.max
    }
}
