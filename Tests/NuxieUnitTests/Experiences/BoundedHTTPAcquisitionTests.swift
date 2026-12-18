import CryptoKit
import Foundation
import Nimble
import Quick
@testable import Nuxie
#if SWIFT_PACKAGE
@testable import NuxieTestSupport
#endif

private func acquisitionSHA256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private final class StreamingHTTPController: @unchecked Sendable {
    let started = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var stops = 0

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stops
    }

    func recordStop() {
        lock.lock()
        stops += 1
        lock.unlock()
    }

}

private final class AcquisitionTestBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func get() -> Value {
        lock.withLock { value }
    }

    func mutate(_ body: (inout Value) -> Void) {
        lock.withLock { body(&value) }
    }
}

private final class RedirectURLProtocol: URLProtocol, @unchecked Sendable {
    enum Action: Sendable {
        case redirect(HTTPURLResponse, URLRequest)
        case response(HTTPURLResponse, Data)
    }

    typealias Handler = @Sendable (URLRequest) -> Action

    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: Handler?

    static func configure(_ handler: @escaping Handler) {
        lock.withLock { self.handler = handler }
    }

    static func reset() {
        lock.withLock { handler = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let current = Self.lock.withLock { Self.handler }
        guard let current else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        switch current(request) {
        case .redirect(let response, let nextRequest):
            client?.urlProtocol(self, wasRedirectedTo: nextRequest, redirectResponse: response)
        case .response(let response, let data):
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

private final class StreamingURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (StreamingURLProtocol) -> Void

    private static let lock = NSLock()
    // nonisolated(unsafe): only accessed under `lock`.
    private nonisolated(unsafe) static var handler: Handler?
    // nonisolated(unsafe): only accessed under `lock`.
    private nonisolated(unsafe) static var stopHandler: (() -> Void)?
    private let stateLock = NSLock()
    private var stopped = false
    private var resolvedStopHandler: (() -> Void)?

    static func configure(
        handler: @escaping Handler,
        stopHandler: @escaping () -> Void
    ) {
        lock.lock()
        self.handler = handler
        self.stopHandler = stopHandler
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        handler = nil
        stopHandler = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.lock.lock()
        let handler = Self.handler
        resolvedStopHandler = Self.stopHandler
        Self.lock.unlock()
        DispatchQueue.global().async { [self] in
            handler?(self)
        }
    }

    override func stopLoading() {
        stateLock.lock()
        let wasStopped = stopped
        stopped = true
        stateLock.unlock()
        guard !wasStopped else { return }

        resolvedStopHandler?()
    }

    func send(response: HTTPURLResponse) {
        guard !isStopped else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }

    func send(data: Data) {
        guard !isStopped else { return }
        client?.urlProtocol(self, didLoad: data)
    }

    func finish() {
        guard !isStopped else { return }
        client?.urlProtocolDidFinishLoading(self)
    }

    private var isStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }
}

final class BoundedHTTPAcquisitionTests: AsyncSpec {
    override class func spec() {
        func streamingSession() -> URLSession {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StreamingURLProtocol.self]
            configuration.urlCache = nil
            return URLSession(configuration: configuration)
        }

        func temporaryDirectory() throws -> URL {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: true
            )
            return url
        }

        describe("BoundedHTTPAcquisition") {
            it("streams through the injected URL session") {
                let url = URL(string: "https://assets.nuxie.test/injected-session.bin")!
                let payload = Data([1, 2, 3, 4])
                let temporaryDirectory = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(
                    at: temporaryDirectory,
                    withIntermediateDirectories: true
                )
                defer {
                    try? FileManager.default.removeItem(at: temporaryDirectory)
                    StubURLProtocol.reset()
                }
                var observedHeader: String?
                StubURLProtocol.register(
                    matcher: { $0.url == url },
                    handler: { request in
                        observedHeader = request.value(forHTTPHeaderField: "X-Injected-Session")
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 200,
                            httpVersion: nil,
                            headerFields: ["Content-Length": "\(payload.count)"]
                        )!
                        return (response, payload)
                    }
                )
                let session = TestURLSessionProvider.createTestSession(
                    additionalHeaders: ["X-Injected-Session": "preserved"]
                )

                let download = try await BoundedHTTPAcquisition.download(
                    from: url,
                    using: session,
                    maximumBytes: payload.count,
                    temporaryDirectory: temporaryDirectory
                )
                defer { try? FileManager.default.removeItem(at: download.temporaryURL) }

                expect(observedHeader).to(equal("preserved"))
                expect(download.byteCount).to(equal(payload.count))
                expect(download.sha256).to(equal(acquisitionSHA256Hex(payload)))
                expect(try Data(contentsOf: download.temporaryURL)).to(equal(payload))
            }

            it("computes inline SHA-256 across multi-chunk streams and zero-byte responses") {
                let url = URL(string: "https://assets.nuxie.test/multi-chunk.bin")!
                let directory = try temporaryDirectory()
                defer {
                    StreamingURLProtocol.reset()
                    try? FileManager.default.removeItem(at: directory)
                }
                let chunks = [
                    Data(repeating: 0x11, count: 65_536),
                    Data(repeating: 0x22, count: 70_000),
                    Data(repeating: 0x33, count: 32_768),
                    Data(repeating: 0x44, count: 12_345),
                ]
                let expected = chunks.reduce(into: Data()) { $0.append($1) }

                let controller = StreamingHTTPController()
                StreamingURLProtocol.configure(
                    handler: { protocolInstance in
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 200,
                            httpVersion: nil,
                            headerFields: ["Content-Length": "\(expected.count)"]
                        )!
                        protocolInstance.send(response: response)
                        for chunk in chunks {
                            protocolInstance.send(data: chunk)
                        }
                        protocolInstance.finish()
                    },
                    stopHandler: controller.recordStop
                )

                let download = try await BoundedHTTPAcquisition.download(
                    from: url,
                    using: streamingSession(),
                    maximumBytes: expected.count,
                    temporaryDirectory: directory
                )
                defer { try? FileManager.default.removeItem(at: download.temporaryURL) }

                expect(download.byteCount).to(equal(expected.count))
                expect(download.sha256).to(equal(acquisitionSHA256Hex(expected)))
                expect(try Data(contentsOf: download.temporaryURL)).to(equal(expected))

                // Zero-byte payload should also compute the canonical empty SHA-256.
                StreamingURLProtocol.configure(
                    handler: { protocolInstance in
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 200,
                            httpVersion: nil,
                            headerFields: ["Content-Length": "0"]
                        )!
                        protocolInstance.send(response: response)
                        protocolInstance.finish()
                    },
                    stopHandler: controller.recordStop
                )
                let emptyDownload = try await BoundedHTTPAcquisition.download(
                    from: url,
                    using: streamingSession(),
                    maximumBytes: 0,
                    temporaryDirectory: directory
                )
                defer { try? FileManager.default.removeItem(at: emptyDownload.temporaryURL) }
                expect(emptyDownload.byteCount).to(equal(0))
                expect(emptyDownload.sha256).to(equal(acquisitionSHA256Hex(Data())))
            }

            it("sets assumesHTTP3Capable on HTTPS requests and leaves HTTP requests false") {
                let httpsURL = URL(string: "https://cdn.nuxie.test/asset.bin")!
                let httpURL = URL(string: "http://localhost:8080/asset.bin")!
                let payload = Data("ok".utf8)
                let directory = try temporaryDirectory()
                defer {
                    try? FileManager.default.removeItem(at: directory)
                    StubURLProtocol.reset()
                }
                let observedByURL = AcquisitionTestBox<[URL: Bool]>([:])
                StubURLProtocol.register(
                    matcher: { $0.url == httpsURL || $0.url == httpURL },
                    handler: { request in
                        let targetURL = request.url!
                        if #available(iOS 15.0, macOS 12.0, *) {
                            observedByURL.mutate {
                                $0[targetURL] = request.assumesHTTP3Capable
                            }
                        }
                        let response = HTTPURLResponse(
                            url: targetURL,
                            statusCode: 200,
                            httpVersion: nil,
                            headerFields: ["Content-Length": "\(payload.count)"]
                        )!
                        return (response, payload)
                    }
                )
                let session = TestURLSessionProvider.createTestSession()

                let httpsDownload = try await BoundedHTTPAcquisition.download(
                    from: httpsURL,
                    using: session,
                    maximumBytes: payload.count,
                    temporaryDirectory: directory
                )
                try? FileManager.default.removeItem(at: httpsDownload.temporaryURL)

                let httpDownload = try await BoundedHTTPAcquisition.download(
                    from: httpURL,
                    using: session,
                    maximumBytes: payload.count,
                    temporaryDirectory: directory
                )
                try? FileManager.default.removeItem(at: httpDownload.temporaryURL)

                if #available(iOS 15.0, macOS 12.0, *) {
                    expect(observedByURL.get()[httpsURL]).to(beTrue())
                    expect(observedByURL.get()[httpURL]).to(beFalse())
                }
            }

            it("enforces redirectValidator through the streaming download delegate") {
                let source = URL(string: "https://assets.nuxie.test/redirect-source.bin")!
                let blockedTarget = URL(string: "https://evil.example/stolen.bin")!
                let allowedTarget = URL(string: "https://assets.nuxie.test/redirect-target.bin")!
                let targetPayload = Data("redirected-ok".utf8)
                let directory = try temporaryDirectory()
                defer {
                    try? FileManager.default.removeItem(at: directory)
                    RedirectURLProtocol.reset()
                }
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [RedirectURLProtocol.self]
                config.urlCache = nil
                let session = URLSession(configuration: config)
                defer { session.invalidateAndCancel() }

                // 1. Cross-origin redirect must be rejected before fetching the blocked target.
                let requestedURLs = AcquisitionTestBox<[URL]>([])
                let redirectedHTTP3 = AcquisitionTestBox<Bool?>(nil)
                RedirectURLProtocol.configure { request in
                    let url = request.url!
                    requestedURLs.mutate { $0.append(url) }
                    if url == source {
                        let response = HTTPURLResponse(
                            url: source,
                            statusCode: 302,
                            httpVersion: nil,
                            headerFields: ["Location": blockedTarget.absoluteString]
                        )!
                        return .redirect(response, URLRequest(url: blockedTarget))
                    }
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: ["Content-Length": "\(targetPayload.count)"]
                    )!
                    return .response(response, targetPayload)
                }

                await expect {
                    try await BoundedHTTPAcquisition.download(
                        from: source,
                        using: session,
                        maximumBytes: targetPayload.count,
                        temporaryDirectory: directory,
                        redirectValidator: { $0.host == "assets.nuxie.test" }
                    )
                }.to(throwError(BoundedHTTPAcquisitionError.httpStatus(302)))
                expect(requestedURLs.get()).to(equal([source]))
                expect(
                    try FileManager.default.contentsOfDirectory(
                        at: directory,
                        includingPropertiesForKeys: nil
                    )
                ).to(beEmpty())

                // 2. Allowed same-origin HTTPS redirect follows, verifies SHA-256, and keeps HTTP/3 enabled.
                requestedURLs.mutate { $0.removeAll() }
                RedirectURLProtocol.configure { request in
                    let url = request.url!
                    requestedURLs.mutate { $0.append(url) }
                    if url == source {
                        let response = HTTPURLResponse(
                            url: source,
                            statusCode: 302,
                            httpVersion: nil,
                            headerFields: ["Location": allowedTarget.absoluteString]
                        )!
                        return .redirect(response, URLRequest(url: allowedTarget))
                    }
                    if #available(iOS 15.0, macOS 12.0, *) {
                        redirectedHTTP3.mutate { $0 = request.assumesHTTP3Capable }
                    }
                    let response = HTTPURLResponse(
                        url: allowedTarget,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: ["Content-Length": "\(targetPayload.count)"]
                    )!
                    return .response(response, targetPayload)
                }

                let download = try await BoundedHTTPAcquisition.download(
                    from: source,
                    using: session,
                    maximumBytes: targetPayload.count,
                    temporaryDirectory: directory,
                    redirectValidator: { $0.host == "assets.nuxie.test" }
                )
                defer { try? FileManager.default.removeItem(at: download.temporaryURL) }

                expect(requestedURLs.get()).to(equal([source, allowedTarget]))
                expect(download.byteCount).to(equal(targetPayload.count))
                expect(download.sha256).to(equal(acquisitionSHA256Hex(targetPayload)))
                if #available(iOS 15.0, macOS 12.0, *) {
                    expect(redirectedHTTP3.get()).to(beTrue())
                }
            }

            it("streams large multi-chunk downloads with backpressure and exact inline SHA-256") {
                let url = URL(string: "https://assets.nuxie.test/large-backpressure.bin")!
                var bytes = [UInt8]()
                bytes.reserveCapacity(1_536 * 1_024)
                for index in 0..<(1_536 * 1_024) {
                    bytes.append(UInt8((index &* 31) & 0xFF))
                }
                let payload = Data(bytes)
                let chunkSize = 48 * 1_024
                let chunks: [Data] = stride(from: 0, to: payload.count, by: chunkSize).map { offset in
                    payload.subdata(in: offset..<min(offset + chunkSize, payload.count))
                }
                let directory = try temporaryDirectory()
                defer {
                    StreamingURLProtocol.reset()
                    try? FileManager.default.removeItem(at: directory)
                }

                let controller = StreamingHTTPController()
                StreamingURLProtocol.configure(
                    handler: { protocolInstance in
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 200,
                            httpVersion: nil,
                            headerFields: ["Content-Length": "\(payload.count)"]
                        )!
                        protocolInstance.send(response: response)
                        for chunk in chunks {
                            protocolInstance.send(data: chunk)
                        }
                        protocolInstance.finish()
                    },
                    stopHandler: controller.recordStop
                )

                let download = try await BoundedHTTPAcquisition.download(
                    from: url,
                    using: streamingSession(),
                    maximumBytes: payload.count,
                    temporaryDirectory: directory
                )
                defer { try? FileManager.default.removeItem(at: download.temporaryURL) }

                expect(download.byteCount).to(equal(payload.count))
                expect(download.sha256).to(equal(acquisitionSHA256Hex(payload)))
                expect(try Data(contentsOf: download.temporaryURL)).to(equal(payload))
            }

            it("rejects a cross-origin redirect before returning a target request") {
                let delegate = BoundedHTTPRedirectDelegate {
                    $0.host == "assets.nuxie.test"
                }
                let source = URL(string: "https://assets.nuxie.test/source.bin")!
                let target = URL(string: "https://evil.example/stolen.bin")!
                let response = HTTPURLResponse(
                    url: source,
                    statusCode: 302,
                    httpVersion: nil,
                    headerFields: ["Location": target.absoluteString]
                )!
                let session = URLSession(configuration: .ephemeral)
                let task = session.dataTask(with: source)
                var followedRequest: URLRequest?
                var redirectedTargetRequests = 0

                delegate.urlSession(
                    session,
                    task: task,
                    willPerformHTTPRedirection: response,
                    newRequest: URLRequest(url: target),
                    completionHandler: {
                        followedRequest = $0
                        if $0 != nil { redirectedTargetRequests += 1 }
                    }
                )

                expect(followedRequest).to(beNil())
                expect(redirectedTargetRequests).to(equal(0))
            }

            it("cancels a delayed chunked response and removes its temporary file") {
                let url = URL(string: "https://assets.nuxie.test/delayed.bin")!
                let directory = try temporaryDirectory()
                defer {
                    StreamingURLProtocol.reset()
                    try? FileManager.default.removeItem(at: directory)
                }
                let controller = StreamingHTTPController()
                let session = streamingSession()
                StreamingURLProtocol.configure(
                    handler: { protocolInstance in
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 200,
                            httpVersion: nil,
                            headerFields: nil
                        )!
                        protocolInstance.send(response: response)
                        protocolInstance.send(data: Data([1]))
                        controller.started.signal()
                        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                            protocolInstance.send(data: Data([2, 3]))
                            protocolInstance.finish()
                        }
                    },
                    stopHandler: controller.recordStop
                )
                let task = Task.detached {
                    try await BoundedHTTPAcquisition.download(
                        from: url,
                        using: session,
                        maximumBytes: 4,
                        temporaryDirectory: directory
                    )
                }
                expect(controller.started.wait(timeout: .now() + 2)).to(equal(.success))

                task.cancel()

                await expect {
                    try await task.value
                }.to(throwError(CancellationError()))
                // Cancellation propagates to the URL protocol asynchronously —
                // poll instead of asserting immediately (load-sensitive race
                // that flaked the macOS lane).
                await expect { controller.stopCount }
                    .toEventually(equal(1), timeout: .seconds(3))
                await expect {
                    try FileManager.default.contentsOfDirectory(
                        at: directory,
                        includingPropertiesForKeys: nil
                    )
                }.toEventually(beEmpty(), timeout: .seconds(3))
            }

            it("rejects Content-Length before receiving body bytes") {
                let url = URL(string: "https://assets.nuxie.test/header-limit.bin")!
                let directory = try temporaryDirectory()
                defer {
                    StreamingURLProtocol.reset()
                    try? FileManager.default.removeItem(at: directory)
                }
                let controller = StreamingHTTPController()
                StreamingURLProtocol.configure(
                    handler: { protocolInstance in
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 200,
                            httpVersion: nil,
                            headerFields: ["Content-Length": "8"]
                        )!
                        protocolInstance.send(response: response)
                        protocolInstance.send(data: Data(repeating: 1, count: 8))
                        protocolInstance.finish()
                    },
                    stopHandler: controller.recordStop
                )

                await expect {
                    try await BoundedHTTPAcquisition.download(
                        from: url,
                        using: streamingSession(),
                        maximumBytes: 4,
                        temporaryDirectory: directory
                    )
                }.to(
                    throwError(
                        BoundedHTTPAcquisitionError.declaredValueExceedsLimit(
                            actual: 8,
                            limit: 4
                        )
                    )
                )
                expect(
                    try FileManager.default.contentsOfDirectory(
                        at: directory,
                        includingPropertiesForKeys: nil
                    )
                ).to(beEmpty())
            }

            it("bounds a chunked body and cleans up after the limit error") {
                let url = URL(string: "https://assets.nuxie.test/chunk-limit.bin")!
                let directory = try temporaryDirectory()
                defer {
                    StreamingURLProtocol.reset()
                    try? FileManager.default.removeItem(at: directory)
                }
                let controller = StreamingHTTPController()
                StreamingURLProtocol.configure(
                    handler: { protocolInstance in
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 200,
                            httpVersion: nil,
                            headerFields: nil
                        )!
                        protocolInstance.send(response: response)
                        protocolInstance.send(data: Data([1, 2]))
                        protocolInstance.send(data: Data([3, 4]))
                        protocolInstance.finish()
                    },
                    stopHandler: controller.recordStop
                )

                await expect {
                    try await BoundedHTTPAcquisition.download(
                        from: url,
                        using: streamingSession(),
                        maximumBytes: 3,
                        temporaryDirectory: directory
                    )
                }.to(
                    throwError(
                        BoundedHTTPAcquisitionError.valueExceedsLimit(
                            actual: 4,
                            limit: 3
                        )
                    )
                )
                expect(
                    try FileManager.default.contentsOfDirectory(
                        at: directory,
                        includingPropertiesForKeys: nil
                    )
                ).to(beEmpty())
            }

            it("does not start a request when already cancelled") {
                let url = URL(string: "https://assets.nuxie.test/cancelled-before-start.bin")!
                let directory = try temporaryDirectory()
                defer {
                    StreamingURLProtocol.reset()
                    try? FileManager.default.removeItem(at: directory)
                }
                let controller = StreamingHTTPController()
                StreamingURLProtocol.configure(
                    handler: { protocolInstance in
                        let response = HTTPURLResponse(
                            url: url,
                            statusCode: 200,
                            httpVersion: nil,
                            headerFields: ["Content-Length": "1"]
                        )!
                        protocolInstance.send(response: response)
                        protocolInstance.send(data: Data([1]))
                        protocolInstance.finish()
                    },
                    stopHandler: controller.recordStop
                )
                let (gateStream, gateContinuation) = AsyncStream.makeStream(of: Void.self)
                let session = streamingSession()
                let task = Task.detached {
                    // Hold the download until the gate opens. Cancellation also
                    // releases the wait, but the task is only cancelled below,
                    // so the download always starts after cancellation is set.
                    for await _ in gateStream { break }
                    return try await BoundedHTTPAcquisition.download(
                        from: url,
                        using: session,
                        maximumBytes: 1,
                        temporaryDirectory: directory
                    )
                }

                task.cancel()
                gateContinuation.yield()
                gateContinuation.finish()

                await expect {
                    try await task.value
                }.to(throwError(CancellationError()))
                expect(controller.stopCount).to(equal(0))
                expect(
                    try FileManager.default.contentsOfDirectory(
                        at: directory,
                        includingPropertiesForKeys: nil
                    )
                ).to(beEmpty())
            }

            it("has one terminal result across response and cancellation races") {
                let url = URL(string: "https://assets.nuxie.test/response-cancel-race.bin")!
                for _ in 0..<10 {
                    let directory = try temporaryDirectory()
                    defer { try? FileManager.default.removeItem(at: directory) }
                    let controller = StreamingHTTPController()
                    StreamingURLProtocol.configure(
                        handler: { protocolInstance in
                            let response = HTTPURLResponse(
                                url: url,
                                statusCode: 200,
                                httpVersion: nil,
                                headerFields: ["Content-Length": "1"]
                            )!
                            protocolInstance.send(response: response)
                            controller.started.signal()
                            DispatchQueue.global().async {
                                protocolInstance.send(data: Data([1]))
                                protocolInstance.finish()
                            }
                        },
                        stopHandler: controller.recordStop
                    )
                    let session = streamingSession()
                    let task = Task.detached {
                        try await BoundedHTTPAcquisition.download(
                            from: url,
                            using: session,
                            maximumBytes: 1,
                            temporaryDirectory: directory
                        )
                    }
                    expect(controller.started.wait(timeout: .now() + 2))
                        .to(equal(.success))
                    task.cancel()

                    do {
                        let download = try await task.value
                        try FileManager.default.removeItem(at: download.temporaryURL)
                    } catch is CancellationError {
                        // Either completion is valid at the response/cancel boundary.
                    } catch {
                        fail("Unexpected terminal error: \(error)")
                    }
                    expect(controller.stopCount).to(beLessThanOrEqualTo(1))
                    expect(
                        try FileManager.default.contentsOfDirectory(
                            at: directory,
                            includingPropertiesForKeys: nil
                        )
                    ).to(beEmpty())
                }
                StreamingURLProtocol.reset()
            }
        }
    }
}
