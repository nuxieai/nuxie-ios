#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import AVFoundation
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import NuxEngine
import QuartzCore
import UIKit

/// One video asset declared by a Nux scene, keyed by its ordinal (`assetID`)
/// and folder path (`path`). Bytes arrive from the edge's byte source and may
/// be missing or fail independently of fonts and pictures so the video's poster
/// remains visible.
package struct NuxMachineVideoSource: Sendable {
    package let assetID: UInt32
    package let path: String
    package var bytes: Data?
    package var fileURL: URL?
    package var fetchFailed: Bool

    package init(
        assetID: UInt32,
        path: String,
        bytes: Data? = nil,
        fileURL: URL? = nil,
        fetchFailed: Bool = false
    ) {
        self.assetID = assetID
        self.path = path
        self.bytes = bytes
        self.fileURL = fileURL
        self.fetchFailed = fetchFailed
    }
}

/// Snapshot of live video host state for tests and diagnostics.
package struct NuxMachineVideoStats: Equatable, Sendable {
    package let activeDecoderCount: Int
    package let activeTempFileURLs: [URL]
    package let pendingPrepareCount: Int
    package let deliveredFrames: UInt64
    package let failedAssetIDs: Set<UInt32>
    package let suspensionReasons: Set<UInt32>
    package let observerCount: Int
    package let resourceBlockedCount: Int
    package let lastPresentedPixelSize: CGSize?
    package let lastFailureReason: String?

    package static let empty = NuxMachineVideoStats(
        activeDecoderCount: 0,
        activeTempFileURLs: [],
        pendingPrepareCount: 0,
        deliveredFrames: 0,
        failedAssetIDs: [],
        suspensionReasons: [],
        observerCount: 0,
        resourceBlockedCount: 0,
        lastPresentedPixelSize: nil,
        lastFailureReason: nil
    )
}

/// Manages AVFoundation decoders for all live `Video` occurrences in one
/// `NuxMachine` screen's `NuxieNativeRuntime`.
///
/// Reuses the shared process-wide `ExperienceVideoDecoderPool`,
/// `ExperienceVideoDecodeCost`, and `ExperienceVideoAudioSession` from
/// `Nux`. All temporary disk files created for `AVURLAsset`, pool
/// reservations, capacity listeners, and audio-session claims are
/// deterministically released when an occurrence disappears, fails, or the
/// host closes or deallocates.
@MainActor
package final class NuxMachineVideoPlayback {
    /// Applies a non-identity video track `preferredTransform` to decoded
    /// `CVPixelBuffer`s before Metal presentation, using a reused IOSurface +
    /// Metal-compatible `CVPixelBufferPool` and pass-through `CIContext`.
    @MainActor
    private final class PixelBufferOrientator {
        private static let sharedContext = CIContext(options: [
            .workingColorSpace: NSNull(),
            .outputColorSpace: NSNull(),
        ])

        private let preferredTransform: CGAffineTransform
        private var pool: CVPixelBufferPool?
        private var poolSize: (width: Int, height: Int) = (0, 0)

        init(preferredTransform: CGAffineTransform) {
            self.preferredTransform = preferredTransform
        }

        func orient(_ buffer: CVPixelBuffer) -> CVPixelBuffer? {
            let srcWidth = CVPixelBufferGetWidth(buffer)
            let srcHeight = CVPixelBufferGetHeight(buffer)
            guard srcWidth > 0, srcHeight > 0 else { return nil }

            let transformedRect = CGRect(x: 0, y: 0, width: srcWidth, height: srcHeight)
                .applying(preferredTransform)
            let dstWidth = Int(abs(transformedRect.width).rounded())
            let dstHeight = Int(abs(transformedRect.height).rounded())
            guard (1...8192).contains(dstWidth),
                  (1...8192).contains(dstHeight),
                  dstWidth * dstHeight <= 16_777_216 else {
                return nil
            }

            if pool == nil || poolSize.width != dstWidth || poolSize.height != dstHeight {
                var newPool: CVPixelBufferPool?
                let attributes: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: dstWidth,
                    kCVPixelBufferHeightKey as String: dstHeight,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [String: Bool](),
                    kCVPixelBufferMetalCompatibilityKey as String: true,
                ]
                let status = CVPixelBufferPoolCreate(
                    kCFAllocatorDefault,
                    nil,
                    attributes as CFDictionary,
                    &newPool
                )
                guard status == kCVReturnSuccess, let createdPool = newPool else {
                    return nil
                }
                pool = createdPool
                poolSize = (dstWidth, dstHeight)
            }
            guard let pool else { return nil }

            var destination: CVPixelBuffer?
            let allocStatus = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &destination)
            guard allocStatus == kCVReturnSuccess, let outBuffer = destination else {
                return nil
            }

            // Convert top-left-origin `preferredTransform` (CoreVideo/AVFoundation)
            // into bottom-left-origin `CIImage` coordinates via Y-flip conjugation:
            // T_ci = F_in ∘ T_topLeft ∘ F_out.
            let topLeftNormalized = preferredTransform.concatenating(
                CGAffineTransform(translationX: -transformedRect.origin.x, y: -transformedRect.origin.y)
            )
            let flipIn = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGFloat(srcHeight))
            let flipOut = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGFloat(dstHeight))
            let ciTransform = flipIn.concatenating(topLeftNormalized).concatenating(flipOut)

            let image = CIImage(cvPixelBuffer: buffer).transformed(by: ciTransform)
            Self.sharedContext.render(
                image,
                to: outBuffer,
                bounds: CGRect(x: 0, y: 0, width: dstWidth, height: dstHeight),
                colorSpace: nil
            )
            return outBuffer
        }
    }

    /// Lock-protected task handle that cancels any still-running background
    /// task on `deinit` (safe from nonisolated deinitializers).
    private final class TaskCancellationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var current: (token: UInt64, task: Task<Void, Never>)?

        var isActive: Bool {
            lock.withLock { current != nil }
        }

        func set(_ task: Task<Void, Never>, token: UInt64) {
            let previous = lock.withLock { () -> Task<Void, Never>? in
                let old = current?.task
                current = (token: token, task: task)
                return old
            }
            previous?.cancel()
        }

        func clear(token: UInt64) {
            lock.withLock {
                if current?.token == token {
                    current = nil
                }
            }
        }

        func cancel() {
            let old = lock.withLock { () -> Task<Void, Never>? in
                let task = current?.task
                current = nil
                return task
            }
            old?.cancel()
        }

        deinit {
            cancel()
        }
    }

    /// Thread-safe `AVAssetImageGenerator` wrapper so `withTaskCancellationHandler`
    /// can cancel active image generation from any thread under strict concurrency.
    private final class CancelableImageGenerator: @unchecked Sendable {
        let generator: AVAssetImageGenerator

        init(asset: AVURLAsset) {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            self.generator = generator
        }

        func cancel() {
            generator.cancelAllCGImageGeneration()
        }
    }

    @MainActor
    private final class Decoder {
        let componentID: Int
        let assetID: UInt32
        let sourceKey: String
        let audioID = UUID()
        let audioPolicy: UInt32
        var hasExplicitPoster: Bool
        let asset: AVURLAsset
        let player: AVPlayer
        let output: AVPlayerItemVideoOutput
        let duration: Double
        var orientator: PixelBufferOrientator?
        var generation: UInt64
        var requestedRate: Float = 1
        var ready = false
        var ended = false
        var seeking = false
        var frameRequestedAfterSeek = false
        var playbackOrSeekStarted: Bool
        var pausedFirstFrameSettled = false
        let pausedFirstFrameBox = TaskCancellationBox()
        var lastPresentedTime: Double?
        var wantsPlay = false
        var failed = false
        var disposed = false

        var holdsExplicitPoster: Bool {
            hasExplicitPoster && !playbackOrSeekStarted
        }

        var needsPausedFirstFrame: Bool {
            !hasExplicitPoster && !playbackOrSeekStarted && !pausedFirstFrameSettled
        }

        init(componentID: Int, assetID: UInt32, sourceKey: String, generation: UInt64, audioPolicy: UInt32,
             hasExplicitPoster: Bool, wantsPlay: Bool,
             asset: AVURLAsset, preferredTransform: CGAffineTransform?, duration: Double) {
            self.componentID = componentID
            self.assetID = assetID
            self.sourceKey = sourceKey
            self.audioPolicy = audioPolicy
            self.hasExplicitPoster = hasExplicitPoster
            self.asset = asset
            self.generation = generation
            self.duration = duration
            self.playbackOrSeekStarted = wantsPlay
            self.orientator = preferredTransform.map(PixelBufferOrientator.init(preferredTransform:))
            output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Bool](),
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ])
            let item = AVPlayerItem(asset: asset)
            item.add(output)
            player = AVPlayer(playerItem: item)
            player.volume = 0
            player.actionAtItemEnd = .pause
        }

        deinit {
            pausedFirstFrameBox.cancel()
        }
    }

    /// Owns a scoped temporary file so `AVURLAsset` has a reliable container
    /// format hint (`.mp4`, `.mov`, `.webm`). Cleaned up explicitly on
    /// occurrence removal, failure, or `close()`, with `deinit` as safety net.
    private final class TempMediaFile: @unchecked Sendable {
        let url: URL
        private let directory: URL
        private let lock = NSLock()
        private var cleaned = false

        init(bytes: Data, path: String, contentType: String) throws {
            let ext = Self.fileExtension(path: path, contentType: contentType)
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("nuxie-machine-video-\(UUID().uuidString)", isDirectory: true)
            self.directory = directory
            self.url = directory.appendingPathComponent("media.\(ext)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            do {
                try bytes.write(to: url, options: .atomic)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }

        var isActive: Bool {
            lock.withLock { !cleaned }
        }

        func cleanup() {
            let shouldRemove = lock.withLock { () -> Bool in
                guard !cleaned else { return false }
                cleaned = true
                return true
            }
            if shouldRemove {
                try? FileManager.default.removeItem(at: directory)
            }
        }

        deinit {
            cleanup()
        }

        static func fileExtension(path: String, contentType: String) -> String {
            let pathExt = URL(fileURLWithPath: path).pathExtension.lowercased()
            if ["mp4", "mov", "m4v", "webm"].contains(pathExt) {
                return pathExt
            }
            switch contentType.lowercased() {
            case "video/quicktime": return "mov"
            case "video/webm": return "webm"
            default: return "mp4"
            }
        }
    }

    /// Thread-safe resource tracker drained deterministically by `close()` and
    /// `deinit`, ensuring zero leaked tasks, observers, temp directories,
    /// decoder pool reservations, capacity listeners, or audio-session claims.
    private final class CleanupBag: @unchecked Sendable {
        private let lock = NSLock()
        private let decoderPool: ExperienceVideoDecoderPool
        private let decoderOwner: UUID
        private let audioSessionUpdater: @MainActor @Sendable (UUID, UInt32, Bool) throws -> Void
        private var closed = false
        private var poolRemoved = false
        private var tempFiles: [ObjectIdentifier: TempMediaFile] = [:]
        private var tasks: [UInt32: (token: UInt64, task: Task<Void, Never>)] = [:]
        private var pausedFirstFrameTasks: [Int: (token: UInt64, task: Task<Void, Never>)] = [:]
        private var observers: [NSObjectProtocol] = []
        private var audioEntries: [UUID: UInt32] = [:]

        init(
            decoderPool: ExperienceVideoDecoderPool,
            decoderOwner: UUID,
            audioSessionUpdater: @escaping @MainActor @Sendable (UUID, UInt32, Bool) throws -> Void
        ) {
            self.decoderPool = decoderPool
            self.decoderOwner = decoderOwner
            self.audioSessionUpdater = audioSessionUpdater
        }

        func register(_ file: TempMediaFile) -> Bool {
            let accepted = lock.withLock { () -> Bool in
                guard !closed else { return false }
                tempFiles[ObjectIdentifier(file)] = file
                return true
            }
            if !accepted { file.cleanup() }
            return accepted
        }

        func unregister(_ file: TempMediaFile) {
            lock.withLock {
                _ = tempFiles.removeValue(forKey: ObjectIdentifier(file))
            }
        }

        func setTask(_ task: Task<Void, Never>, token: UInt64, for assetID: UInt32) {
            let (old, rejected) = lock.withLock { () -> (Task<Void, Never>?, Task<Void, Never>?) in
                if closed {
                    return (nil, task)
                }
                let previous = tasks.removeValue(forKey: assetID)?.task
                tasks[assetID] = (token: token, task: task)
                return (previous, nil)
            }
            old?.cancel()
            rejected?.cancel()
        }

        func cancelTask(for assetID: UInt32) {
            let old = lock.withLock { tasks.removeValue(forKey: assetID)?.task }
            old?.cancel()
        }

        /// Removes a completed task without cancelling it, only if its token
        /// still matches the active task for `assetID`.
        func finishTask(for assetID: UInt32, token: UInt64) {
            lock.withLock {
                if tasks[assetID]?.token == token {
                    _ = tasks.removeValue(forKey: assetID)
                }
            }
        }

        func setPausedFirstFrameTask(_ task: Task<Void, Never>, token: UInt64, for componentID: Int) {
            let (old, rejected) = lock.withLock { () -> (Task<Void, Never>?, Task<Void, Never>?) in
                if closed {
                    return (nil, task)
                }
                let previous = pausedFirstFrameTasks.removeValue(forKey: componentID)?.task
                pausedFirstFrameTasks[componentID] = (token: token, task: task)
                return (previous, nil)
            }
            old?.cancel()
            rejected?.cancel()
        }

        func cancelPausedFirstFrameTask(for componentID: Int) {
            let old = lock.withLock { pausedFirstFrameTasks.removeValue(forKey: componentID)?.task }
            old?.cancel()
        }

        func finishPausedFirstFrameTask(for componentID: Int, token: UInt64) {
            lock.withLock {
                if pausedFirstFrameTasks[componentID]?.token == token {
                    _ = pausedFirstFrameTasks.removeValue(forKey: componentID)
                }
            }
        }

        func addObserver(_ observer: NSObjectProtocol) {
            let accepted = lock.withLock { () -> Bool in
                guard !closed else { return false }
                observers.append(observer)
                return true
            }
            if !accepted {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        func trackAudio(id: UUID, policy: UInt32) {
            lock.withLock {
                guard !closed else { return }
                audioEntries[id] = policy
            }
        }

        func untrackAudio(id: UUID) {
            lock.withLock {
                _ = audioEntries.removeValue(forKey: id)
            }
        }

        var activeTempFileURLs: [URL] {
            lock.withLock {
                tempFiles.values.filter(\.isActive).map(\.url).sorted { $0.path < $1.path }
            }
        }

        var observerCount: Int {
            lock.withLock { observers.count }
        }

        func drain() {
            let (filesToClean, tasksToCancel, observersToRemove, audioToRelease, shouldRemovePool) = lock.withLock {
                () -> ([TempMediaFile], [Task<Void, Never>], [NSObjectProtocol], [(UUID, UInt32)], Bool) in
                closed = true
                let files = Array(tempFiles.values)
                let running = tasks.values.map(\.task) + pausedFirstFrameTasks.values.map(\.task)
                let tokens = observers
                let audio = audioEntries.map { ($0.key, $0.value) }
                let removePool = !poolRemoved
                poolRemoved = true
                tempFiles.removeAll()
                tasks.removeAll()
                pausedFirstFrameTasks.removeAll()
                observers.removeAll()
                audioEntries.removeAll()
                return (files, running, tokens, audio, removePool)
            }
            for task in tasksToCancel { task.cancel() }
            for observer in observersToRemove { NotificationCenter.default.removeObserver(observer) }
            for file in filesToClean { file.cleanup() }
            if shouldRemovePool || !audioToRelease.isEmpty {
                let pool = decoderPool
                let owner = decoderOwner
                let updater = audioSessionUpdater
                let releaseSharedResources: @MainActor () -> Void = {
                    if shouldRemovePool {
                        pool.remove(owner: owner)
                    }
                    for (audioID, policy) in audioToRelease {
                        try? updater(audioID, policy, false)
                    }
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        releaseSharedResources()
                    }
                } else {
                    Task { @MainActor in
                        releaseSharedResources()
                    }
                }
            }
        }

        deinit {
            drain()
        }
    }

    private enum MediaSourceInput: Sendable {
        case fileURL(URL)
        case bytes(Data)
    }

    private final class PreparedMedia: @unchecked Sendable {
        /// Scoped temporary file owned by playback when prepared from in-memory bytes;
        /// `nil` when `asset` reads directly from a caller-owned cached file URL.
        let tempFile: TempMediaFile?
        let asset: AVURLAsset
        let preferredTransform: CGAffineTransform?
        let duration: Double
        let decodeCost: UInt64

        init(tempFile: TempMediaFile?, asset: AVURLAsset, preferredTransform: CGAffineTransform?,
             duration: Double, decodeCost: UInt64) {
            self.tempFile = tempFile
            self.asset = asset
            self.preferredTransform = preferredTransform
            self.duration = duration
            self.decodeCost = decodeCost
        }
    }

    private struct PendingPrepare {
        let token: UInt64
        let task: Task<Void, Never>
    }

    private let runtime: NuxieNativeRuntime
    package let decoderOwner = UUID()
    private let decoderPool: ExperienceVideoDecoderPool
    private let audioSessionUpdater: @MainActor @Sendable (UUID, UInt32, Bool) throws -> Void
    private let explicitPosterResolver: @MainActor @Sendable (Int) async -> Bool
    private let pausedFirstFrameDecodeHook: (@Sendable (Int) async -> Void)?
    private let prepareHook: (@Sendable (UInt32) async -> Void)?
    private let postAdmitHook: (@MainActor () async -> Void)?
    private let onNeedsFrame: @Sendable () -> Void
    private let cleanupBag: CleanupBag

    private var viewport: CGRect
    private var visibleOccurrences: Set<Int> = []
    private var liveAssetIDs: Set<UInt32> = []
    private var assetIDByComponentID: [Int: UInt32] = [:]
    private var sourcesByAssetID: [UInt32: NuxMachineVideoSource] = [:]
    private var assetIDByPath: [String: UInt32] = [:]
    private var preparedMedia: [UInt32: PreparedMedia] = [:]
    private var prepareTasks: [UInt32: PendingPrepare] = [:]
    private var nextPrepareToken: UInt64 = 0
    private var nextPausedFirstFrameToken: UInt64 = 0
    private var failedAssets: Set<UInt32> = []
    private var reportedFailures: Set<Int> = []
    private var resourceBlocked: Set<Int> = []
    private var decoders: [Decoder] = []
    private var suspensionReasons: Set<UInt32> = []
    private var suspensionGenerationByReason: [UInt32: UInt64] = [:]
    private var reconciling = false
    private var needsReconcileAfterCurrent = false
    private var epoch: UInt64 = 0
    private var closed = false
    private(set) var deliveredFrames: UInt64 = 0
    private var lastPresentedPixelSize: CGSize?
    private var lastFailureReason: String?

    package init(
        runtime: NuxieNativeRuntime,
        sources: [NuxMachineVideoSource],
        viewport: CGRect,
        decoderPool: ExperienceVideoDecoderPool = .shared,
        audioSessionUpdater: @escaping @MainActor @Sendable (UUID, UInt32, Bool) throws -> Void = {
            try ExperienceVideoAudioSession.update(id: $0, policy: $1, audible: $2)
        },
        explicitPosterResolver: (@MainActor @Sendable (Int) async -> Bool)? = nil,
        pausedFirstFrameDecodeHook: (@Sendable (Int) async -> Void)? = nil,
        prepareHook: (@Sendable (UInt32) async -> Void)? = nil,
        postAdmitHook: (@MainActor () async -> Void)? = nil,
        onNeedsFrame: @escaping @Sendable () -> Void
    ) {
        self.runtime = runtime
        self.viewport = viewport
        self.decoderPool = decoderPool
        self.audioSessionUpdater = audioSessionUpdater
        self.explicitPosterResolver = explicitPosterResolver ?? { componentID in
            // Pure read-only query (`elapsed >= timeout`, `optional: false`):
            // returns `2` (`Readiness::Poster`) when the runtime occurrence has
            // an authored poster image and `3` (`Readiness::Unavailable`) when
            // `poster=` was omitted (UNIV-8051). Re-queried dynamically while
            // paused so late-decoding or dynamically attached/cleared posters
            // take effect immediately.
            let decision = (try? await runtime.videoReadiness(
                componentID: componentID,
                elapsedSeconds: 1,
                timeoutSeconds: 0,
                optional: false
            )) ?? 3
            return decision == 2
        }
        self.pausedFirstFrameDecodeHook = pausedFirstFrameDecodeHook
        self.prepareHook = prepareHook
        self.postAdmitHook = postAdmitHook
        self.onNeedsFrame = onNeedsFrame
        self.cleanupBag = CleanupBag(
            decoderPool: decoderPool,
            decoderOwner: decoderOwner,
            audioSessionUpdater: audioSessionUpdater
        )
        for source in sources {
            sourcesByAssetID[source.assetID] = source
            assetIDByPath[source.path] = source.assetID
        }
        decoderPool.setCapacityListener(owner: decoderOwner) { [weak self] in
            guard let self, !self.closed, self.suspensionReasons.isEmpty, !self.resourceBlocked.isEmpty else { return }
            self.onNeedsFrame()
        }
        observeLifecycle()
    }

    /// Snapshot of current decoder, temp-file, task, and suspension state.
    package var stats: NuxMachineVideoStats {
        NuxMachineVideoStats(
            activeDecoderCount: decoders.filter { !$0.disposed }.count,
            activeTempFileURLs: cleanupBag.activeTempFileURLs,
            pendingPrepareCount: prepareTasks.count,
            deliveredFrames: deliveredFrames,
            failedAssetIDs: failedAssets,
            suspensionReasons: suspensionReasons,
            observerCount: cleanupBag.observerCount,
            resourceBlockedCount: resourceBlocked.count,
            lastPresentedPixelSize: lastPresentedPixelSize,
            lastFailureReason: lastFailureReason
        )
    }

    /// Updates a video source once the edge's byte source answers for `path`.
    /// When replacement bytes or file URL differ from an already-loaded source,
    /// active decoders and prepared media for `assetID` are invalidated so playback
    /// restarts cleanly from `0`.
    package func updateSource(path: String, bytes: Data? = nil, fileURL: URL? = nil, failed: Bool) {
        guard !closed, let assetID = assetIDByPath[path], var source = sourcesByAssetID[assetID] else { return }
        let incomingHasPayload = fileURL != nil || bytes != nil
        let existingHasPayload = source.fileURL != nil || source.bytes != nil
        let payloadReplaced: Bool
        if let fileURL {
            payloadReplaced = existingHasPayload && (source.fileURL != fileURL || source.bytes != nil)
        } else if let bytes {
            payloadReplaced = existingHasPayload && (source.bytes != bytes || source.fileURL != nil)
        } else {
            payloadReplaced = false
        }
        let changed = (!existingHasPayload && incomingHasPayload) || payloadReplaced || (source.fetchFailed != failed)
        if let fileURL {
            source.fileURL = fileURL
            source.bytes = nil
        } else if let bytes {
            source.bytes = bytes
            source.fileURL = nil
        }
        source.fetchFailed = failed
        sourcesByAssetID[assetID] = source
        if failed {
            failedAssets.insert(assetID)
            cleanupAsset(assetID)
        } else if incomingHasPayload {
            if payloadReplaced {
                for decoder in decoders where decoder.assetID == assetID && !decoder.disposed {
                    dispose(decoder)
                }
                decoders.removeAll { $0.assetID == assetID || $0.disposed }
                cleanupAsset(assetID)
            }
            failedAssets.remove(assetID)
            for (componentID, mappedAssetID) in assetIDByComponentID where mappedAssetID == assetID {
                reportedFailures.remove(componentID)
            }
        }
        if changed, suspensionReasons.isEmpty {
            onNeedsFrame()
        }
    }

    /// Whether the frame path may hand the runtime a decoded picture.
    /// When an explicit `poster=` is authored (`holdsExplicitPoster == true`),
    /// decoded frames are held back until playback or a seek begins (UNIV-8051).
    nonisolated static func framePathPresents(
        ready: Bool,
        seeking: Bool,
        suspended: Bool,
        holdsExplicitPoster: Bool = false
    ) -> Bool {
        ready && !seeking && !suspended && !holdsExplicitPoster
    }

    /// Whether an occurrence represents an empty/cleared dynamic source (`""`).
    private nonisolated static func isEmptySource(_ occurrence: NuxieNativeVideoOccurrence) -> Bool {
        occurrence.sourceKey.isEmpty || occurrence.assetID == UInt32.max
    }

    /// Reconciles live `Video` occurrences, steps each decoder, reports clocks,
    /// and presents newly decoded pixel buffers before the frame renders.
    /// Returns `true` only while at least one video needs another frame tick.
    package func tick() async -> Bool {
        guard !closed else { return false }
        let tickEpoch = epoch
        do {
            try await reconcile()
        } catch {
            // Runtime closed or unavailable; do not crash or spin.
            return false
        }
        guard !closed, epoch == tickEpoch else { return false }

        var active = false
        let currentDecoders = decoders
        for decoder in currentDecoders where !decoder.disposed {
            let item = decoder.player.currentItem
            let seconds = decoder.player.currentTime().seconds
            let observation: UInt32
            if decoder.failed || item?.status == .failed {
                observation = 6
            } else if !decoder.ready && item?.status == .readyToPlay {
                decoder.ready = true
                observation = 1
            } else if decoder.ready && !decoder.seeking && !decoder.ended
                        && seconds.isFinite && seconds >= decoder.duration - 0.001 {
                decoder.ended = true
                observation = 3
            } else if decoder.player.timeControlStatus == .playing {
                observation = 2
            } else if decoder.player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                observation = 4
            } else {
                observation = 0
            }

            let actions: [NuxieNativeVideoAction]
            do {
                actions = try await runtime.videoStep(
                    componentID: decoder.componentID,
                    observation: observation,
                    generation: decoder.generation,
                    value: observation == 1 ? decoder.duration : 0
                )
            } catch {
                dispose(decoder)
                continue
            }
            guard !closed, epoch == tickEpoch else { return false }

            if observation == 6 {
                if let err = item?.error {
                    lastFailureReason = "playerItem: \(err)"
                } else if decoder.failed {
                    lastFailureReason = "decoder.failed"
                }
                await apply(actions, to: decoder)
                if !decoder.disposed { dispose(decoder) }
                failedAssets.insert(decoder.assetID)
                reportedFailures.insert(decoder.componentID)
                cleanupAssetIfUnused(decoder.assetID)
                continue
            }

            guard !decoder.disposed else { continue }
            await apply(actions, to: decoder)
            guard !closed, epoch == tickEpoch, !decoder.disposed else { continue }

            let clock = decoder.player.currentTime().seconds
            do {
                try await runtime.videoClock(
                    componentID: decoder.componentID,
                    generation: decoder.generation,
                    seconds: clock.isFinite ? clock : 0,
                    rate: Double(decoder.player.rate),
                    playing: decoder.player.timeControlStatus == .playing,
                    available: decoder.ready && !decoder.seeking
                )
            } catch {
                dispose(decoder)
                continue
            }
            guard !closed, epoch == tickEpoch, !decoder.disposed else { continue }

            if !decoder.playbackOrSeekStarted {
                let stillLive = await refreshExplicitPosterState(for: decoder, tickEpoch: tickEpoch)
                guard stillLive else {
                    if closed || epoch != tickEpoch { return false }
                    continue
                }
            }

            if decoder.ready, !decoder.seeking, suspensionReasons.isEmpty,
               decoder.needsPausedFirstFrame, !decoder.playbackOrSeekStarted {
                await presentPausedFirstFrameIfNeeded(for: decoder, tickEpoch: tickEpoch)
            } else if Self.framePathPresents(ready: decoder.ready, seeking: decoder.seeking,
                                             suspended: !suspensionReasons.isEmpty,
                                             holdsExplicitPoster: decoder.holdsExplicitPoster) {
                let time = decoder.frameRequestedAfterSeek
                    ? decoder.player.currentTime()
                    : decoder.output.itemTime(forHostTime: CACurrentMediaTime())
                if decoder.frameRequestedAfterSeek || decoder.output.hasNewPixelBuffer(forItemTime: time) {
                    var displayTime = CMTime.invalid
                    if let rawBuffer = decoder.output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &displayTime) {
                        let generation = decoder.generation
                        decoder.frameRequestedAfterSeek = false
                        let orientedBuffer: CVPixelBuffer? = if let orientator = decoder.orientator {
                            orientator.orient(rawBuffer)
                        } else {
                            rawBuffer
                        }
                        if let buffer = orientedBuffer {
                            let width = CVPixelBufferGetWidth(buffer)
                            let height = CVPixelBufferGetHeight(buffer)
                            if width > 0, height > 0, width <= 8192, height <= 8192, width * height <= 16_777_216 {
                                let presentationSeconds = displayTime.seconds.isFinite ? displayTime.seconds : (clock.isFinite ? clock : 0)
                                do {
                                    try await runtime.videoPresent(
                                        componentID: decoder.componentID,
                                        generation: generation,
                                        seconds: presentationSeconds,
                                        pixelBuffer: NuxieNativeVideoPixelBuffer(buffer)
                                    )
                                    decoder.lastPresentedTime = presentationSeconds
                                    lastPresentedPixelSize = CGSize(width: width, height: height)
                                    deliveredFrames += 1
                                } catch {
                                    // Stale generation or removed occurrence; do not crash.
                                }
                            } else {
                                decoder.failed = true
                                dispose(decoder)
                                failedAssets.insert(decoder.assetID)
                                cleanupAssetIfUnused(decoder.assetID)
                                continue
                            }
                        } else {
                            decoder.failed = true
                            lastFailureReason = "orientPixelBuffer returned nil"
                            dispose(decoder)
                            failedAssets.insert(decoder.assetID)
                            cleanupAssetIfUnused(decoder.assetID)
                            continue
                        }
                    }
                }
            }
            guard !closed, epoch == tickEpoch else { return false }
            if !decoder.disposed && !decoder.failed {
                let decoderActive = suspensionReasons.isEmpty && (
                    !decoder.ready
                    || decoder.seeking
                    || decoder.frameRequestedAfterSeek
                    || decoder.pausedFirstFrameBox.isActive
                    || decoder.player.timeControlStatus != .paused
                )
                active = active || decoderActive
            }
        }

        decoders.removeAll { $0.disposed }
        for assetID in failedAssets {
            cleanupAssetIfUnused(assetID)
        }
        return active
    }

    /// Suspends or resumes playback for a given reason (1 = covered/occluded,
    /// 2 = backgrounded, 4 = audio interruption). Resuming one reason never
    /// clears other active reasons.
    package func setSuspended(reason: UInt32, enabled: Bool) async {
        guard !closed else { return }
        let changed = enabled ? suspensionReasons.insert(reason).inserted : suspensionReasons.remove(reason) != nil
        guard changed else { return }
        suspensionGenerationByReason[reason, default: 0] &+= 1
        let capturedReasonGen = suspensionGenerationByReason[reason]
        if enabled {
            for decoder in decoders where !decoder.disposed {
                cancelPausedFirstFrameTask(for: decoder)
                decoder.player.pause()
                try? updateAudioSession(for: decoder, audible: false)
            }
        }
        let capturedEpoch = epoch
        if enabled {
            let liveBeforeReconcile = (try? await runtime.videos()) ?? []
            guard !closed, epoch == capturedEpoch, suspensionGenerationByReason[reason] == capturedReasonGen else { return }
            for occurrence in liveBeforeReconcile where occurrence.state != 7 && occurrence.state != 8 {
                try? await runtime.videoCommand(
                    componentID: occurrence.componentID,
                    kind: 6,
                    value: 1,
                    reason: reason
                )
                guard !closed, epoch == capturedEpoch, suspensionGenerationByReason[reason] == capturedReasonGen else { return }
            }
        }
        try? await reconcile()
        guard !closed, epoch == capturedEpoch, suspensionGenerationByReason[reason] == capturedReasonGen else { return }
        if !enabled {
            let liveAfterReconcile = (try? await runtime.videos()) ?? []
            guard !closed, epoch == capturedEpoch, suspensionGenerationByReason[reason] == capturedReasonGen else { return }
            for occurrence in liveAfterReconcile where occurrence.state != 7 && occurrence.state != 8 {
                try? await runtime.videoCommand(
                    componentID: occurrence.componentID,
                    kind: 6,
                    value: 0,
                    reason: reason
                )
                guard !closed, epoch == capturedEpoch, suspensionGenerationByReason[reason] == capturedReasonGen else { return }
            }
        } else {
            let currentDecoders = decoders
            for decoder in currentDecoders where !decoder.disposed {
                if suspensionReasons.contains(reason) {
                    decoder.player.pause()
                }
            }
        }
        _ = await tick()
        guard !closed, epoch == capturedEpoch, suspensionGenerationByReason[reason] == capturedReasonGen else { return }
        if !enabled, suspensionReasons.isEmpty {
            onNeedsFrame()
        }
    }

    func handleAudioInterruption(_ type: AVAudioSession.InterruptionType,
                                 options: AVAudioSession.InterruptionOptions) async {
        guard !closed else { return }
        switch type {
        case .began:
            await setSuspended(reason: 4, enabled: true)
        case .ended:
            if !options.contains(.shouldResume) {
                if let videos = try? await runtime.videos() {
                    for video in videos where !closed {
                        try? await runtime.videoCommand(componentID: video.componentID, kind: 1, value: 0)
                    }
                }
            }
            await setSuspended(reason: 4, enabled: false)
        @unknown default:
            break
        }
    }

    /// Deterministically releases every decoder, cancels in-flight asset loads,
    /// removes notification observers, releases decoder pool reservations and
    /// capacity listeners, releases audio-session claims, and deletes all
    /// temporary files on disk.
    package func close() {
        guard !closed else { return }
        closed = true
        epoch &+= 1
        needsReconcileAfterCurrent = false
        suspensionGenerationByReason.removeAll()
        prepareTasks.removeAll()
        for decoder in decoders {
            dispose(decoder)
        }
        decoders.removeAll()
        preparedMedia.removeAll()
        sourcesByAssetID.removeAll()
        assetIDByPath.removeAll()
        assetIDByComponentID.removeAll()
        failedAssets.removeAll()
        reportedFailures.removeAll()
        resourceBlocked.removeAll()
        liveAssetIDs.removeAll()
        visibleOccurrences.removeAll()
        cleanupBag.drain()
    }

    deinit {
        cleanupBag.drain()
    }

    // MARK: - Reconciliation & Admission

    private func reconcile() async throws {
        guard !closed else { return }
        if reconciling {
            needsReconcileAfterCurrent = true
            return
        }
        reconciling = true
        defer {
            reconciling = false
            needsReconcileAfterCurrent = false
        }
        repeat {
            needsReconcileAfterCurrent = false
            try await reconcileOnce()
        } while needsReconcileAfterCurrent && !closed
    }

    private func reconcileOnce() async throws {
        guard !closed else { return }
        let capturedEpoch = epoch

        if let size = try? await runtime.layoutSize(), size.width > 0, size.height > 0 {
            viewport = CGRect(origin: .zero, size: size)
        }
        guard !closed, epoch == capturedEpoch else { return }

        var occurrences = try await runtime.videos()
        guard !closed, epoch == capturedEpoch else { return }

        visibleOccurrences = try await runtime.visibleVideoIDs(occurrences.map(\.componentID), viewport: viewport)
        guard !closed, epoch == capturedEpoch else { return }

        let liveComponentIDs = Set(occurrences.map(\.componentID))
        let occurrenceByComponentID = Dictionary(uniqueKeysWithValues: occurrences.map { ($0.componentID, $0) })
        assetIDByComponentID = Dictionary(uniqueKeysWithValues: occurrences.map { ($0.componentID, $0.assetID) })
        let activeVisibleAssets = Set(
            occurrences
                .filter {
                    visibleOccurrences.contains($0.componentID)
                        && !Self.isEmptySource($0)
                        && $0.state != 7
                        && $0.state != 8
                        && !failedAssets.contains($0.assetID)
                }
                .map(\.assetID)
        )
        liveAssetIDs = activeVisibleAssets

        // Release decoders whose occurrences vanished, switched dynamic sources,
        // or were cleared to an empty source (`""`), resetting playback to 0.
        for decoder in decoders {
            guard let current = occurrenceByComponentID[decoder.componentID] else {
                dispose(decoder)
                continue
            }
            if Self.isEmptySource(current)
                || decoder.assetID != current.assetID
                || decoder.sourceKey != current.sourceKey {
                dispose(decoder)
                reportedFailures.remove(decoder.componentID)
                resourceBlocked.remove(decoder.componentID)
            }
        }
        decoders.removeAll { !liveComponentIDs.contains($0.componentID) || $0.disposed }
        resourceBlocked.formIntersection(liveComponentIDs)
        reportedFailures.formIntersection(liveComponentIDs)

        // Cancel async loads and delete temp files for assets with no live visible occurrence.
        for assetID in Array(prepareTasks.keys) where !activeVisibleAssets.contains(assetID) {
            prepareTasks.removeValue(forKey: assetID)?.task.cancel()
            cleanupBag.cancelTask(for: assetID)
        }
        for assetID in Array(preparedMedia.keys) where !activeVisibleAssets.contains(assetID) {
            cleanupAsset(assetID)
        }
        failedAssets.formIntersection(Set(occurrences.filter { !Self.isEmptySource($0) }.map(\.assetID)))

        // Start async preparation for newly visible/live assets, or report missing/failed ones.
        for occurrence in occurrences where occurrence.state != 7 && occurrence.state != 8 {
            guard !closed, epoch == capturedEpoch else { return }
            if Self.isEmptySource(occurrence) {
                // Empty dynamic video URL `""` renders empty without faulting (UNIV-8051).
                continue
            }
            if occurrence.embedded {
                failedAssets.insert(occurrence.assetID)
                await reportFailureOnce(for: occurrence)
                continue
            }
            if preparedMedia[occurrence.assetID] != nil {
                continue
            }
            guard let source = source(for: occurrence) else {
                failedAssets.insert(occurrence.assetID)
                await reportFailureOnce(for: occurrence)
                continue
            }
            if source.fetchFailed {
                // Keep retryable fetch failures out of terminal runtime state 7
                // (`PlaybackState::Failed`) so `refreshAssets()` / `updateSource`
                // with valid bytes can still recover and play cleanly.
                failedAssets.insert(occurrence.assetID)
                continue
            }
            if failedAssets.contains(occurrence.assetID) {
                await reportFailureOnce(for: occurrence)
                continue
            }
            if let fileURL = source.fileURL {
                if !fileURL.isFileURL {
                    failedAssets.insert(occurrence.assetID)
                    await reportFailureOnce(for: occurrence)
                } else if visibleOccurrences.contains(occurrence.componentID),
                          suspensionReasons.isEmpty,
                          prepareTasks[occurrence.assetID] == nil {
                    startPrepare(
                        assetID: occurrence.assetID,
                        path: source.path,
                        contentType: occurrence.contentType,
                        input: .fileURL(fileURL)
                    )
                }
            } else if let bytes = source.bytes {
                if bytes.isEmpty {
                    failedAssets.insert(occurrence.assetID)
                    await reportFailureOnce(for: occurrence)
                } else if visibleOccurrences.contains(occurrence.componentID),
                          suspensionReasons.isEmpty,
                          prepareTasks[occurrence.assetID] == nil {
                    startPrepare(
                        assetID: occurrence.assetID,
                        path: source.path,
                        contentType: occurrence.contentType,
                        input: .bytes(bytes)
                    )
                }
            }
        }

        guard !closed, epoch == capturedEpoch else { return }
        let admission = try await admit(occurrences)
        guard !closed, epoch == capturedEpoch else {
            for componentID in admission.admitted
            where !decoders.contains(where: { $0.componentID == componentID && !$0.disposed }) {
                decoderPool.release(owner: decoderOwner, componentID: componentID)
            }
            return
        }
        occurrences = admission.occurrences
        let admittedIDs = admission.admitted
        let liveAfterAdmit = Set(occurrences.map(\.componentID))

        // Open AVPlayer decoders ONLY for occurrences explicitly admitted by `decoderPool`.
        for occurrence in occurrences {
            guard !closed, epoch == capturedEpoch else { break }
            guard admittedIDs.contains(occurrence.componentID),
                  !Self.isEmptySource(occurrence),
                  !resourceBlocked.contains(occurrence.componentID),
                  suspensionReasons.isEmpty,
                  occurrence.state != 7, occurrence.state != 8,
                  !decoders.contains(where: { $0.componentID == occurrence.componentID && !$0.disposed }),
                  let media = preparedMedia[occurrence.assetID] else { continue }

            let hasExplicitPoster = await explicitPosterResolver(occurrence.componentID)
            guard !closed, epoch == capturedEpoch,
                  suspensionReasons.isEmpty,
                  !decoders.contains(where: { $0.componentID == occurrence.componentID && !$0.disposed }) else {
                continue
            }

            let decoder = Decoder(
                componentID: occurrence.componentID,
                assetID: occurrence.assetID,
                sourceKey: occurrence.sourceKey,
                generation: occurrence.generation,
                audioPolicy: occurrence.audioPolicy,
                hasExplicitPoster: hasExplicitPoster,
                wantsPlay: occurrence.wantsPlay,
                asset: media.asset,
                preferredTransform: media.preferredTransform,
                duration: media.duration
            )
            // Publish ownership before any await so close() or reentrant ticks see it.
            decoders.append(decoder)
            for reason in suspensionReasons {
                try? await runtime.videoCommand(
                    componentID: occurrence.componentID,
                    kind: 6,
                    value: suspensionReasons.contains(reason) ? 1 : 0,
                    reason: reason
                )
                guard !closed, epoch == capturedEpoch else { break }
            }
        }

        // Withdraw any pool admission/demand that did not end up owning a live
        // decoder (e.g., occurrence vanished, suspended, or closed across an await).
        let unownedAdmitted = Set(admittedIDs.filter { componentID in
            let ownsDecoder = decoders.contains { $0.componentID == componentID && !$0.disposed }
            return !ownsDecoder || !liveAfterAdmit.contains(componentID)
        })
        if !unownedAdmitted.isEmpty {
            decoderPool.withdraw(owner: decoderOwner, componentIDs: unownedAdmitted)
        }
    }

    private func admit(_ occurrences: [NuxieNativeVideoOccurrence]) async throws
        -> (occurrences: [NuxieNativeVideoOccurrence], admitted: Set<Int>) {
        let capturedEpoch = epoch
        for video in occurrences where !Self.isEmptySource(video) && video.state != 7 && video.state != 8 {
            let actions = (try? await runtime.videoStep(
                componentID: video.componentID,
                observation: 0,
                generation: video.generation
            )) ?? []
            guard !closed, epoch == capturedEpoch else { return ([], []) }
            if let decoder = decoders.first(where: { $0.componentID == video.componentID && !$0.disposed }) {
                await apply(actions, to: decoder)
            }
        }
        let current = try await runtime.videos()
        guard !closed, epoch == capturedEpoch else { return ([], []) }
        visibleOccurrences = try await runtime.visibleVideoIDs(current.map(\.componentID), viewport: viewport)
        guard !closed, epoch == capturedEpoch else { return ([], []) }

        let demands: [Int: ExperienceVideoDecoderPool.Request] = Dictionary(uniqueKeysWithValues: current.map { video in
            let cost = Self.isEmptySource(video) ? 0 : (preparedMedia[video.assetID]?.decodeCost ?? 0)
            let canDecode = visibleOccurrences.contains(video.componentID)
                && !Self.isEmptySource(video)
                && suspensionReasons.isEmpty
                && video.state != 7
                && video.state != 8
                && !failedAssets.contains(video.assetID)
                && cost > 0
            return (video.componentID, ExperienceVideoDecoderPool.Request(
                pixelsPerSecond: cost,
                priority: video.priority,
                visible: canDecode
            ))
        })

        var returnedAdmitted = false
        defer {
            if !returnedAdmitted {
                withdrawUnownedDemands(Set(demands.keys))
            }
        }
        let admitted = try decoderPool.update(owner: decoderOwner, requests: demands)
        let choices: [NuxieNativeVideoAllocation] = current.map {
            admitted.contains($0.componentID) ? .platformManaged : .poster
        }

        // Always close & reclaim denied decoders BEFORE admitting new ones.
        for (index, video) in current.enumerated()
        where video.state != 7 && video.state != 8 {
            let blocked = choices[index] == .poster
            let hasDecoder = decoders.contains(where: { $0.componentID == video.componentID && !$0.disposed })
            if blocked && (hasDecoder || (!resourceBlocked.contains(video.componentID) && preparedMedia[video.assetID] != nil)) {
                if let decoder = decoders.first(where: { $0.componentID == video.componentID }) {
                    dispose(decoder)
                }
                decoders.removeAll { $0.componentID == video.componentID }
                decoderPool.release(owner: decoderOwner, componentID: video.componentID)
                if resourceBlocked.insert(video.componentID).inserted {
                    _ = try? await runtime.reclaimVideoDecoder(componentID: video.componentID, blocked: true)
                    guard !closed, epoch == capturedEpoch else { return ([], []) }
                }
            }
        }

        for (index, video) in current.enumerated()
        where choices[index] == .platformManaged && resourceBlocked.contains(video.componentID) {
            _ = try? await runtime.reclaimVideoDecoder(componentID: video.componentID, blocked: false)
            guard !closed, epoch == capturedEpoch else { return ([], []) }
            resourceBlocked.remove(video.componentID)
        }

        if let postAdmitHook {
            await postAdmitHook()
        }
        let refreshed = try await runtime.videos()
        returnedAdmitted = true
        return (refreshed, admitted)
    }

    private func withdrawUnownedDemands(_ candidateIDs: Set<Int>) {
        let unowned = Set(candidateIDs.filter { componentID in
            !decoders.contains(where: { $0.componentID == componentID && !$0.disposed })
        })
        if !unowned.isEmpty {
            decoderPool.withdraw(owner: decoderOwner, componentIDs: unowned)
        }
    }

    // MARK: - Media Preparation

    private func startPrepare(assetID: UInt32, path: String, contentType: String, input: MediaSourceInput) {
        let capturedEpoch = epoch
        nextPrepareToken &+= 1
        let token = nextPrepareToken
        let bag = cleanupBag
        let hook = prepareHook
        let task = Task<Void, Never>.detached(priority: .userInitiated) { [weak self] in
            if let hook {
                await hook(assetID)
            }
            let result = await Self.prepareOnBackground(
                input: input,
                path: path,
                contentType: contentType,
                bag: bag
            )
            let cancelled = Task.isCancelled
            await MainActor.run { [weak self] in
                guard let self else {
                    if case .success(let prepared) = result { prepared.tempFile?.cleanup() }
                    return
                }
                let isCurrent = self.prepareTasks[assetID]?.token == token
                if isCurrent {
                    self.prepareTasks.removeValue(forKey: assetID)
                    self.cleanupBag.finishTask(for: assetID, token: token)
                }
                guard isCurrent, !self.closed, self.epoch == capturedEpoch, !cancelled else {
                    if case .success(let prepared) = result, let tempFile = prepared.tempFile {
                        tempFile.cleanup()
                        self.cleanupBag.unregister(tempFile)
                    }
                    return
                }
                switch result {
                case .success(let media):
                    guard self.liveAssetIDs.contains(assetID) else {
                        if let tempFile = media.tempFile {
                            tempFile.cleanup()
                            self.cleanupBag.unregister(tempFile)
                        }
                        return
                    }
                    self.preparedMedia[assetID] = media
                    if self.suspensionReasons.isEmpty {
                        self.onNeedsFrame()
                    }
                case .failure(let error):
                    if error is CancellationError { return }
                    self.lastFailureReason = "prepare: \(error)"
                    self.failedAssets.insert(assetID)
                    if self.suspensionReasons.isEmpty {
                        self.onNeedsFrame()
                    }
                }
            }
        }
        prepareTasks[assetID] = PendingPrepare(token: token, task: task)
        cleanupBag.setTask(task, token: token, for: assetID)
    }

    private nonisolated static func prepareOnBackground(
        input: MediaSourceInput,
        path: String,
        contentType: String,
        bag: CleanupBag
    ) async -> Result<PreparedMedia, any Error> {
        do {
            try Task.checkCancellation()
            let mediaURL: URL
            let tempFile: TempMediaFile?
            switch input {
            case .fileURL(let url):
                guard url.isFileURL else {
                    throw NuxieNativeRuntimeError.invalidNativeValue("video file URL must be a local file URL")
                }
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                let fileSize = (attributes[.size] as? NSNumber)?.intValue ?? 0
                guard fileSize > 0 else {
                    throw NuxieNativeRuntimeError.invalidNativeValue("video file is empty")
                }
                mediaURL = url
                tempFile = nil
            case .bytes(let bytes):
                let created = try TempMediaFile(bytes: bytes, path: path, contentType: contentType)
                guard bag.register(created) else {
                    created.cleanup()
                    return .failure(CancellationError())
                }
                mediaURL = created.url
                tempFile = created
            }
            do {
                try Task.checkCancellation()
                let asset = AVURLAsset(url: mediaURL)
                let playable = try await asset.load(.isPlayable)
                try Task.checkCancellation()
                let cmDuration = try await asset.load(.duration)
                let duration = cmDuration.seconds
                try Task.checkCancellation()
                let tracks = try await asset.loadTracks(withMediaType: .video)
                try Task.checkCancellation()
                guard playable, duration.isFinite, duration > 0, let track = tracks.first else {
                    throw NuxieNativeRuntimeError.invalidNativeValue("video is not playable on this device")
                }
                let preferredTransform = try await readNonIdentityTransform(for: track)
                try Task.checkCancellation()
                let decodeCost: UInt64
                if let exact = try? await ExperienceVideoDecodeCost.read(url: mediaURL), exact > 0 {
                    decodeCost = exact
                } else {
                    decodeCost = try await fallbackDecodeCost(for: track)
                }
                try Task.checkCancellation()
                return .success(PreparedMedia(
                    tempFile: tempFile,
                    asset: asset,
                    preferredTransform: preferredTransform,
                    duration: duration,
                    decodeCost: decodeCost
                ))
            } catch {
                if let tempFile {
                    tempFile.cleanup()
                    bag.unregister(tempFile)
                }
                return .failure(error)
            }
        } catch {
            return .failure(error)
        }
    }

    private nonisolated static func readNonIdentityTransform(for track: AVAssetTrack) async throws -> CGAffineTransform? {
        let naturalSize = try await track.load(.naturalSize)
        let preferredTransform = try await track.load(.preferredTransform)
        guard !isEffectivelyIdentity(preferredTransform) else {
            return nil
        }
        let transformedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let renderWidth = Int(abs(transformedRect.width).rounded())
        let renderHeight = Int(abs(transformedRect.height).rounded())
        guard (1...8192).contains(renderWidth),
              (1...8192).contains(renderHeight),
              renderWidth * renderHeight <= 16_777_216 else {
            throw NuxieNativeRuntimeError.invalidNativeValue("video dimensions exceed limits")
        }
        return preferredTransform
    }

    private nonisolated static func isEffectivelyIdentity(_ t: CGAffineTransform) -> Bool {
        abs(t.a - 1) < 1e-4 && abs(t.b) < 1e-4 && abs(t.c) < 1e-4 && abs(t.d - 1) < 1e-4
            && abs(t.tx) < 1e-3 && abs(t.ty) < 1e-3
    }

    private nonisolated static func fallbackDecodeCost(for track: AVAssetTrack) async throws -> UInt64 {
        let natural = try await track.load(.naturalSize)
        let nominal = try await track.load(.nominalFrameRate)
        let width = Int(abs(natural.width).rounded())
        let height = Int(abs(natural.height).rounded())
        guard (1...16384).contains(width), (1...16384).contains(height) else {
            throw NuxieNativeRuntimeError.invalidNativeValue("video dimensions exceed limits")
        }
        let fps = nominal.isFinite && nominal > 0 ? min(max(UInt64(ceil(Double(nominal))), 1), 120) : 30
        return UInt64(width) * UInt64(height) * fps
    }

    // MARK: - Actions & Cleanup

    /// Test helper to apply a sequence of runtime video actions to a live decoder.
    package func applyActionsForTesting(_ actions: [NuxieNativeVideoAction], componentID: Int) async {
        guard let decoder = decoders.first(where: { $0.componentID == componentID && !$0.disposed }) else { return }
        await apply(actions, to: decoder)
    }

    /// Test helper to inspect whether the live decoder's AVPlayer is currently playing.
    package func decoderRateForTesting(componentID: Int) -> Float? {
        decoders.first(where: { $0.componentID == componentID && !$0.disposed })?.player.rate
    }

    /// Test helper to inspect whether the live decoder is currently seeking.
    package func decoderIsSeekingForTesting(componentID: Int) -> Bool? {
        decoders.first(where: { $0.componentID == componentID && !$0.disposed })?.seeking
    }

    /// Test helper to inspect the live decoder's current generation.
    package func decoderGenerationForTesting(componentID: Int) -> UInt64? {
        decoders.first(where: { $0.componentID == componentID && !$0.disposed })?.generation
    }

    /// Test helper to inspect whether the live decoder has ended playback.
    package func decoderEndedForTesting(componentID: Int) -> Bool? {
        decoders.first(where: { $0.componentID == componentID && !$0.disposed })?.ended
    }

    /// Test helper to inspect whether the live decoder is currently holding its
    /// explicit authored poster until playback or seek begins.
    package func decoderHoldsExplicitPosterForTesting(componentID: Int) -> Bool? {
        decoders.first(where: { $0.componentID == componentID && !$0.disposed })?.holdsExplicitPoster
    }

    /// Test helper to inspect the live decoder's current playback time in seconds.
    package func decoderCurrentTimeForTesting(componentID: Int) -> Double? {
        decoders.first(where: { $0.componentID == componentID && !$0.disposed })?.player.currentTime().seconds
    }

    /// Test helper that runs the production background preparation path for
    /// `assetID` (preferring direct `fileURL` over in-memory `bytes`) and records
    /// the prepared media on this playback host.
    package func prepareSourceForTesting(
        assetID: UInt32,
        contentType: String = "video/mp4"
    ) async throws -> (assetURL: URL, duration: Double, decodeCost: UInt64, usedTempFile: Bool) {
        guard !closed, let source = sourcesByAssetID[assetID] else {
            throw NuxieNativeRuntimeError.invalidNativeValue("missing video source for asset \(assetID)")
        }
        let input: MediaSourceInput
        if let fileURL = source.fileURL {
            input = .fileURL(fileURL)
        } else if let bytes = source.bytes {
            input = .bytes(bytes)
        } else {
            throw NuxieNativeRuntimeError.invalidNativeValue("video source \(assetID) has neither fileURL nor bytes")
        }
        let result = await Self.prepareOnBackground(
            input: input,
            path: source.path,
            contentType: contentType,
            bag: cleanupBag
        )
        let media = try result.get()
        if closed {
            if let tempFile = media.tempFile {
                tempFile.cleanup()
                cleanupBag.unregister(tempFile)
            }
            throw CancellationError()
        }
        preparedMedia[assetID] = media
        return (
            assetURL: media.asset.url,
            duration: media.duration,
            decodeCost: media.decodeCost,
            usedTempFile: media.tempFile != nil
        )
    }

    private func cancelPausedFirstFrameTask(for decoder: Decoder) {
        decoder.pausedFirstFrameBox.cancel()
        cleanupBag.cancelPausedFirstFrameTask(for: decoder.componentID)
    }

    private func refreshExplicitPosterState(for decoder: Decoder, tickEpoch: UInt64) async -> Bool {
        guard !closed, epoch == tickEpoch, !decoder.disposed else { return false }
        guard !decoder.playbackOrSeekStarted else { return true }
        let resolved = await explicitPosterResolver(decoder.componentID)
        guard !closed, epoch == tickEpoch, !decoder.disposed else { return false }
        guard !decoder.playbackOrSeekStarted else { return true }
        let previous = decoder.hasExplicitPoster
        decoder.hasExplicitPoster = resolved
        if resolved {
            cancelPausedFirstFrameTask(for: decoder)
            if !previous {
                // Explicit poster dynamically attached while paused; allow
                // frame 0 to decode again if the poster is later cleared.
                decoder.pausedFirstFrameSettled = false
            }
        }
        return true
    }

    /// Decodes and presents frame 0 once ready for a paused video whose
    /// `poster=` was omitted (UNIV-8051). Tries `AVPlayerItemVideoOutput`
    /// first and falls back to a one-shot `AVAssetImageGenerator` decode at
    /// time 0 so paused never-played items reliably display frame 0.
    private func presentPausedFirstFrameIfNeeded(for decoder: Decoder, tickEpoch: UInt64) async {
        guard !closed, epoch == tickEpoch, !decoder.disposed,
              decoder.needsPausedFirstFrame, !decoder.playbackOrSeekStarted else { return }

        if pausedFirstFrameDecodeHook == nil {
            var displayTime = CMTime.invalid
            if let rawBuffer = decoder.output.copyPixelBuffer(forItemTime: .zero, itemTimeForDisplay: &displayTime) {
                let orientedBuffer: CVPixelBuffer? = if let orientator = decoder.orientator {
                    orientator.orient(rawBuffer)
                } else {
                    rawBuffer
                }
                if let buffer = orientedBuffer {
                    let width = CVPixelBufferGetWidth(buffer)
                    let height = CVPixelBufferGetHeight(buffer)
                    if width > 0, height > 0, width <= 8192, height <= 8192, width * height <= 16_777_216 {
                        let seconds = displayTime.seconds.isFinite ? displayTime.seconds : 0
                        decoder.pausedFirstFrameSettled = true
                        do {
                            try await runtime.videoPresent(
                                componentID: decoder.componentID,
                                generation: decoder.generation,
                                seconds: seconds,
                                pixelBuffer: NuxieNativeVideoPixelBuffer(buffer)
                            )
                            decoder.lastPresentedTime = seconds
                            lastPresentedPixelSize = CGSize(width: width, height: height)
                            deliveredFrames += 1
                        } catch {
                            // Stale generation or removed occurrence; do not crash.
                        }
                        return
                    }
                }
            }
        }

        guard !decoder.pausedFirstFrameBox.isActive else { return }
        nextPausedFirstFrameToken &+= 1
        let token = nextPausedFirstFrameToken
        let componentID = decoder.componentID
        let asset = decoder.asset
        let generation = decoder.generation
        let capturedEpoch = epoch
        let decodeHook = pausedFirstFrameDecodeHook
        let task = Task<Void, Never>.detached(priority: .userInitiated) { [weak self, weak decoder] in
            if let decodeHook {
                await decodeHook(componentID)
            }
            guard !Task.isCancelled else { return }
            let decoded = await Self.decodeFirstFrameOnBackground(asset: asset)
            guard !Task.isCancelled else { return }
            await self?.finishPausedFirstFrame(
                decoder: decoder,
                token: token,
                generation: generation,
                capturedEpoch: capturedEpoch,
                decoded: decoded
            )
        }
        decoder.pausedFirstFrameBox.set(task, token: token)
        cleanupBag.setPausedFirstFrameTask(task, token: token, for: componentID)
    }

    private func finishPausedFirstFrame(
        decoder: Decoder?,
        token: UInt64,
        generation: UInt64,
        capturedEpoch: UInt64,
        decoded: DecodedFirstFrame?
    ) async {
        guard let decoder else { return }
        decoder.pausedFirstFrameBox.clear(token: token)
        cleanupBag.finishPausedFirstFrameTask(for: decoder.componentID, token: token)
        guard !closed, epoch == capturedEpoch,
              !decoder.disposed, decoder.generation == generation,
              !decoder.playbackOrSeekStarted,
              suspensionReasons.isEmpty else { return }

        // Re-check explicit poster status right before presenting frame 0 so a
        // late-decoding or dynamically attached runtime `poster=` is never
        // overwritten by an in-flight background decode (UNIV-8369).
        let hasExplicitPosterNow = await explicitPosterResolver(decoder.componentID)
        guard !closed, epoch == capturedEpoch,
              !decoder.disposed, decoder.generation == generation,
              !decoder.playbackOrSeekStarted,
              suspensionReasons.isEmpty else { return }
        decoder.hasExplicitPoster = hasExplicitPosterNow
        if hasExplicitPosterNow {
            decoder.pausedFirstFrameSettled = false
            return
        }
        guard decoder.needsPausedFirstFrame else { return }
        decoder.pausedFirstFrameSettled = true
        guard let decoded else { return }
        do {
            try await runtime.videoPresent(
                componentID: decoder.componentID,
                generation: generation,
                seconds: decoded.seconds,
                pixelBuffer: decoded.pixelBuffer
            )
            guard !closed, epoch == capturedEpoch,
                  !decoder.disposed, decoder.generation == generation,
                  !decoder.playbackOrSeekStarted else { return }
            decoder.lastPresentedTime = decoded.seconds
            lastPresentedPixelSize = decoded.size
            deliveredFrames += 1
            if suspensionReasons.isEmpty {
                onNeedsFrame()
            }
        } catch {
            // Stale generation or removed occurrence; do not crash.
        }
    }

    private struct DecodedFirstFrame: Sendable {
        let pixelBuffer: NuxieNativeVideoPixelBuffer
        let size: CGSize
        let seconds: Double
    }

    private nonisolated static func decodeFirstFrameOnBackground(asset: AVURLAsset) async -> DecodedFirstFrame? {
        guard !Task.isCancelled else { return nil }
        let cancelable = CancelableImageGenerator(asset: asset)
        do {
            let (cgImage, actualTime): (CGImage, CMTime) = try await withTaskCancellationHandler {
                if #available(iOS 16.0, *) {
                    let result = try await cancelable.generator.image(at: .zero)
                    return (result.image, result.actualTime)
                } else {
                    var actual = CMTime.zero
                    let image = try cancelable.generator.copyCGImage(at: .zero, actualTime: &actual)
                    return (image, actual)
                }
            } onCancel: {
                cancelable.cancel()
            }
            guard !Task.isCancelled else { return nil }
            guard let buffer = pixelBuffer(from: cgImage) else { return nil }
            let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
            let seconds = actualTime.seconds.isFinite ? max(0, actualTime.seconds) : 0
            return DecodedFirstFrame(
                pixelBuffer: NuxieNativeVideoPixelBuffer(buffer),
                size: size,
                seconds: seconds
            )
        } catch {
            return nil
        }
    }

    private nonisolated static func pixelBuffer(from cgImage: CGImage) -> CVPixelBuffer? {
        let width = cgImage.width
        let height = cgImage.height
        guard (1...8192).contains(width),
              (1...8192).contains(height),
              width * height <= 16_777_216 else {
            return nil
        }
        var created: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Bool](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &created
        )
        guard status == kCVReturnSuccess, let buffer = created else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let context = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }

    private func updateAudioSession(for decoder: Decoder, audible: Bool) throws {
        if audible {
            cleanupBag.trackAudio(id: decoder.audioID, policy: decoder.audioPolicy)
            do {
                try audioSessionUpdater(decoder.audioID, decoder.audioPolicy, true)
            } catch {
                cleanupBag.untrackAudio(id: decoder.audioID)
                throw error
            }
        } else {
            cleanupBag.untrackAudio(id: decoder.audioID)
            try audioSessionUpdater(decoder.audioID, decoder.audioPolicy, false)
        }
    }

    private func syncPlayBlockedGeneration(for decoder: Decoder) async {
        // Bound retries in case the runtime keeps advancing generations while
        // still handling chained seek/reenter drains cleanly.
        for _ in 0..<4 {
            guard !closed, !decoder.disposed else { return }
            let sentGeneration = decoder.generation
            let drained = (try? await runtime.videoStep(
                componentID: decoder.componentID,
                observation: 5,
                generation: sentGeneration
            )) ?? []
            guard !closed, !decoder.disposed else { return }
            // Apply non-play actions drained before `observed_play_blocked` (such as
            // queued seeks or disposes) while dropping stale pre-block `Play` actions.
            let nonPlayActions = drained.filter { $0.kind != 0 }
            if !nonPlayActions.isEmpty {
                await apply(nonPlayActions, to: decoder)
            }
            guard !closed, !decoder.disposed else { return }
            if decoder.generation == sentGeneration {
                return
            }
        }
    }

    private func handleAudioActivationBlocked(for decoder: Decoder) async {
        decoder.wantsPlay = false
        decoder.player.pause()
        try? updateAudioSession(for: decoder, audible: false)
        await syncPlayBlockedGeneration(for: decoder)
    }

    @discardableResult
    private func startOrResumePlayback(for decoder: Decoder) async -> Bool {
        guard !closed, !decoder.disposed else { return false }
        guard suspensionReasons.isEmpty else {
            decoder.player.pause()
            return false
        }
        do {
            try updateAudioSession(for: decoder, audible: decoder.player.volume > 0)
            if !decoder.seeking {
                decoder.player.playImmediately(atRate: decoder.requestedRate)
            }
            return false
        } catch {
            await handleAudioActivationBlocked(for: decoder)
            return true
        }
    }

    private func apply(_ actions: [NuxieNativeVideoAction], to decoder: Decoder) async {
        var audioBlockedGeneration: UInt64?
        for action in actions {
            guard !closed, !decoder.disposed else { return }
            switch action.kind {
            case 0: // play
                if audioBlockedGeneration != nil { continue }
                decoder.wantsPlay = true
                decoder.playbackOrSeekStarted = true
                cancelPausedFirstFrameTask(for: decoder)
                let currentSeconds = decoder.player.currentTime().seconds
                let isAtEnd = decoder.ended
                    || (decoder.ready && decoder.duration > 0 && currentSeconds.isFinite
                        && currentSeconds >= decoder.duration - 0.001)
                if isAtEnd && !decoder.seeking {
                    // Unpausing an ended video automatically rewinds to 0 and replays (UNIV-8051).
                    decoder.ended = false
                    decoder.seeking = true
                    decoder.frameRequestedAfterSeek = false
                    decoder.player.pause()
                    let generation = decoder.generation
                    let seekEpoch = epoch
                    decoder.player.seek(
                        to: .zero,
                        toleranceBefore: .zero,
                        toleranceAfter: .zero
                    ) { [weak self, weak decoder] finished in
                        Task { @MainActor in
                            guard let self, let decoder,
                                  !self.closed, self.epoch == seekEpoch,
                                  decoder.generation == generation, !decoder.disposed else { return }
                            decoder.seeking = false
                            decoder.frameRequestedAfterSeek = finished
                            decoder.failed = !finished
                            if finished && decoder.wantsPlay && self.suspensionReasons.isEmpty {
                                await self.startOrResumePlayback(for: decoder)
                            } else if !finished {
                                try? self.updateAudioSession(for: decoder, audible: false)
                            }
                            guard !self.closed, self.epoch == seekEpoch,
                                  decoder.generation == generation, !decoder.disposed else { return }
                            if self.suspensionReasons.isEmpty {
                                self.onNeedsFrame()
                            }
                        }
                    }
                } else if await startOrResumePlayback(for: decoder) {
                    audioBlockedGeneration = decoder.generation
                }
            case 1: // pause
                decoder.wantsPlay = false
                decoder.player.pause()
                try? updateAudioSession(for: decoder, audible: false)
            case 2: // seek
                decoder.generation = action.generation
                decoder.ended = false
                decoder.seeking = true
                decoder.frameRequestedAfterSeek = false
                decoder.playbackOrSeekStarted = true
                cancelPausedFirstFrameTask(for: decoder)
                decoder.player.pause()
                let generation = action.generation
                let seekEpoch = epoch
                decoder.player.seek(
                    to: CMTime(seconds: action.value, preferredTimescale: 600),
                    toleranceBefore: .zero,
                    toleranceAfter: .zero
                ) { [weak self, weak decoder] finished in
                    Task { @MainActor in
                        guard let self, let decoder,
                              !self.closed, self.epoch == seekEpoch,
                              decoder.generation == generation, !decoder.disposed else { return }
                        decoder.seeking = false
                        decoder.frameRequestedAfterSeek = finished
                        decoder.failed = !finished
                        if finished && decoder.wantsPlay && self.suspensionReasons.isEmpty {
                            await self.startOrResumePlayback(for: decoder)
                        } else if !finished {
                            try? self.updateAudioSession(for: decoder, audible: false)
                        }
                        guard !self.closed, self.epoch == seekEpoch,
                              decoder.generation == generation, !decoder.disposed else { return }
                        if self.suspensionReasons.isEmpty {
                            self.onNeedsFrame()
                        }
                    }
                }
                if let blockedGeneration = audioBlockedGeneration,
                   decoder.generation != blockedGeneration {
                    await syncPlayBlockedGeneration(for: decoder)
                    audioBlockedGeneration = decoder.generation
                }
            case 3: // rate
                decoder.requestedRate = Float(action.value)
                if decoder.player.rate != 0 {
                    decoder.player.rate = decoder.requestedRate
                }
            case 4: // volume
                decoder.player.volume = Float(action.value)
                let audible = decoder.player.volume > 0 && decoder.player.rate != 0
                do {
                    try updateAudioSession(for: decoder, audible: audible)
                } catch {
                    await handleAudioActivationBlocked(for: decoder)
                    audioBlockedGeneration = decoder.generation
                }
            case 5: // dispose
                dispose(decoder)
            default:
                break
            }
        }
    }

    private func dispose(_ decoder: Decoder) {
        guard !decoder.disposed else { return }
        decoder.disposed = true
        cancelPausedFirstFrameTask(for: decoder)
        decoder.orientator = nil
        decoder.player.pause()
        decoder.player.replaceCurrentItem(with: nil)
        decoderPool.release(owner: decoderOwner, componentID: decoder.componentID)
        try? updateAudioSession(for: decoder, audible: false)
    }

    private func cleanupAsset(_ assetID: UInt32) {
        prepareTasks.removeValue(forKey: assetID)?.task.cancel()
        cleanupBag.cancelTask(for: assetID)
        if let media = preparedMedia.removeValue(forKey: assetID), let tempFile = media.tempFile {
            tempFile.cleanup()
            cleanupBag.unregister(tempFile)
        }
    }

    private func cleanupAssetIfUnused(_ assetID: UInt32) {
        let hasLiveDecoder = decoders.contains { $0.assetID == assetID && !$0.disposed }
        if !hasLiveDecoder {
            cleanupAsset(assetID)
        }
    }

    private func source(for occurrence: NuxieNativeVideoOccurrence) -> NuxMachineVideoSource? {
        if let direct = sourcesByAssetID[occurrence.assetID] {
            return direct
        }
        if let byPathID = assetIDByPath[occurrence.sourceKey] {
            return sourcesByAssetID[byPathID]
        }
        return nil
    }

    private func reportFailureOnce(for occurrence: NuxieNativeVideoOccurrence) async {
        guard reportedFailures.insert(occurrence.componentID).inserted else { return }
        _ = try? await runtime.videoStep(
            componentID: occurrence.componentID,
            observation: 6,
            generation: occurrence.generation
        )
    }

    private func observeLifecycle() {
        let background = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                // Stop output immediately before the async suspension round runs.
                for decoder in self.decoders where !decoder.disposed {
                    decoder.player.pause()
                }
            }
            Task { @MainActor [weak self] in
                await self?.setSuspended(reason: 2, enabled: true)
            }
        }
        cleanupBag.addObserver(background)

        let foreground = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.setSuspended(reason: 2, enabled: false)
            }
        }
        cleanupBag.addObserver(foreground)

        let interruption = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor [weak self] in
                guard let type, let interruption = AVAudioSession.InterruptionType(rawValue: type) else { return }
                await self?.handleAudioInterruption(
                    interruption,
                    options: AVAudioSession.InterruptionOptions(rawValue: options)
                )
            }
        }
        cleanupBag.addObserver(interruption)
    }
}
#endif
