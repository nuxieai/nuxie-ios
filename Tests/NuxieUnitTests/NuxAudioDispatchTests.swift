#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import AVFoundation
import CryptoKit
import Foundation
import XCTest
@testable import Nux
@testable import NuxEngine
@testable import NuxMachine

/// End-to-end unit & integration tests proving declarative `"nux/audio"`
/// (`play_audio` / `stop_audio`) parity across `Scene3dAudioPlayer`,
/// `NuxMachineEdge`, and standalone `NuxSession` using real PRMP v44 plans
/// compiled with `nux@33129b9c6` on plain Primer screens with zero `<scene3d>`.
final class NuxAudioDispatchTests: XCTestCase {
    // MARK: - Deterministic Mock Backend & Helpers

    private final class MockAudioBackend: Scene3dAudioBackend, @unchecked Sendable {
        struct StartedVoice: Equatable {
            let id: UInt64
            let path: String
            let byteCount: Int
            let volume: Float
            let pitch: Float
            let looping: Bool
            let muted: Bool
            let paused: Bool
        }

        private let lock = NSLock()
        private let failStartPaths: Set<String>
        private(set) var started: [StartedVoice] = []
        private(set) var stoppedIds: [UInt64] = []
        private(set) var disposed = false
        private var endCallbacks: [UInt64: @Sendable (UInt64) -> Void] = [:]

        init(failStartPaths: Set<String> = []) {
            self.failStartPaths = failStartPaths
        }

        func startVoice(
            id: UInt64,
            path: String,
            bytes: Data,
            volume: Float,
            pitch: Float,
            looping: Bool,
            muted: Bool,
            paused: Bool,
            onEnded: @escaping @Sendable (UInt64) -> Void
        ) -> Bool {
            lock.withLock {
                if failStartPaths.contains(path) {
                    return false
                }
                started.append(StartedVoice(
                    id: id,
                    path: path,
                    byteCount: bytes.count,
                    volume: volume,
                    pitch: pitch,
                    looping: looping,
                    muted: muted,
                    paused: paused
                ))
                endCallbacks[id] = onEnded
                return true
            }
        }

        func stopVoice(id: UInt64) {
            lock.withLock {
                stoppedIds.append(id)
                endCallbacks.removeValue(forKey: id)
            }
        }

        func setMuted(_ muted: Bool) {}
        func setPaused(_ paused: Bool) {}
        func invalidateClip(path: String) {}

        func dispose() {
            lock.withLock {
                disposed = true
                endCallbacks.removeAll()
            }
        }

        func simulateEnded(id: UInt64) {
            let callback: (@Sendable (UInt64) -> Void)? = lock.withLock {
                endCallbacks.removeValue(forKey: id)
            }
            callback?(id)
        }

        func snapshotStarted() -> [StartedVoice] {
            lock.withLock { started }
        }

        func snapshotStoppedIds() -> [UInt64] {
            lock.withLock { stoppedIds }
        }

        var isDisposed: Bool {
            lock.withLock { disposed }
        }
    }

    private struct StaticByteSource: NuxMachineByteSource {
        let payloads: [String: Data]
        let allowSyncCache: Bool

        init(payloads: [String: Data], allowSyncCache: Bool = false) {
            self.payloads = payloads
            self.allowSyncCache = allowSyncCache
        }

        func bytes(for path: String) async throws -> Data {
            guard let data = payloads[path] else {
                throw NuxMachineByteSourceFault.noFile(path)
            }
            return data
        }

        func cachedBytesSync(for path: String, maxBytes: Int) -> Data? {
            guard allowSyncCache, let data = payloads[path], data.count <= maxBytes else {
                return nil
            }
            return data
        }
    }

    private final class GatedByteSource: NuxMachineByteSource, @unchecked Sendable {
        private let lock = NSLock()
        private let payloads: [String: Data]
        private var waiters: [String: [CheckedContinuation<Data, any Error>]] = [:]
        private var released = false

        init(payloads: [String: Data]) {
            self.payloads = payloads
        }

        func bytes(for path: String) async throws -> Data {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<Data, any Error>? = lock.withLock {
                    if released {
                        if let data = payloads[path] {
                            return .success(data)
                        }
                        return .failure(NuxMachineByteSourceFault.noFile(path))
                    }
                    waiters[path, default: []].append(continuation)
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        }

        func releaseAll() {
            let pending: [(String, [CheckedContinuation<Data, any Error>])] = lock.withLock {
                released = true
                let copy = Array(waiters)
                waiters.removeAll()
                return copy
            }
            for (path, list) in pending {
                let result: Result<Data, any Error> = payloads[path].map { .success($0) }
                    ?? .failure(NuxMachineByteSourceFault.noFile(path))
                for cont in list {
                    cont.resume(with: result)
                }
            }
        }
    }

    private final class RejectingStore: NuxMachineStore, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var receivedCalls: [NuxMachineCall] = []

        func perform(_ call: NuxMachineCall) -> Task<NuxMachineReply, any Error> {
            lock.withLock { receivedCalls.append(call) }
            return Task {
                throw NuxMachineStoreFault.unknownExtern(call.externName)
            }
        }

        func snapshotCalls() -> [NuxMachineCall] {
            lock.withLock { receivedCalls }
        }
    }

    private final class CallRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var calls: [(library: String?, name: String)] = []

        func record(library: String?, name: String) {
            lock.withLock { calls.append((library, name)) }
        }

        func snapshot() -> [(library: String?, name: String)] {
            lock.withLock { calls }
        }
    }

    private static func makePCM16MonoWAV(
        sampleRate: Int = 44_100,
        sampleCount: Int = 2_205,
        frequencyHz: Double = 440.0
    ) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let bytesPerSample = Int(bitsPerSample / 8)
        let dataByteCount = sampleCount * Int(numChannels) * bytesPerSample
        let riffChunkSize = UInt32(36 + dataByteCount)
        let byteRate = UInt32(sampleRate * Int(numChannels) * bytesPerSample)
        let blockAlign = UInt16(Int(numChannels) * bytesPerSample)

        var data = Data(capacity: 44 + dataByteCount)
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: "RIFF".utf8)
        appendLE(riffChunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(numChannels)
        appendLE(UInt32(sampleRate))
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(UInt32(dataByteCount))

        let angularStep = 2.0 * Double.pi * frequencyHz / Double(sampleRate)
        for index in 0..<sampleCount {
            let sample = Int16(sin(angularStep * Double(index)) * 8_000.0)
            appendLE(sample)
        }
        return data
    }

    private static func makeMP3SyncStub(frames: Int = 4) -> Data {
        var frame = Data([0xFF, 0xFB, 0x90, 0x00])
        frame.append(Data(repeating: 0, count: 413))
        var out = Data(capacity: frame.count * frames)
        for _ in 0..<frames {
            out.append(frame)
        }
        return out
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Compiled PRMP v44 Fixtures (`nux@0.19.0`, zero `<scene3d>`)

    /// Standalone Primer plan compiled with `nux build --standalone`:
    /// - `on opened`: `play_audio(src="sfx/bed.mp3", volume=0.35, loop=true)` + pushes plain `Home()`
    /// - `cmd == "chime"`: `play_audio(src="sfx/chime.wav", volume=0.85, pitch=1.15)`
    /// - `cmd == "ambience"`: `play_audio(src="sfx/ambience.wav", volume=0.5, pitch=1.0, loop=true)`
    /// - `cmd == "stop_bed"`: `stop_audio(src="sfx/bed.mp3")`
    /// - `cmd == "stop_all"`: `stop_audio()`
    /// - `cmd == "finish"`: `play_audio(src="sfx/chime.wav", volume=0.9)` + `exit`
    /// - `cmd == "close_stack"`: `play_audio(src="sfx/chime.wav", volume=0.9)` + `nav = back(nav)`
    /// - `cmd == "ping"`: `custom_ping(tag="ok")`
    private static let standaloneAudioPlanBase64: String = [
        "UFJNUCwAAQAAAAAAAAABAAAAAAAAAAABEQAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAACQAAAAACCQcAAAAH",
        "BgAAAAQAAAAABwoAAAAAAAAAAAkBAAAABwoAAAABAAAAAAcLAAAAAQAAAAAHDAAAAAAAAAAABwwAAAAAAAAAAAcMAAAAAwAA",
        "AAAPAAAAAwAAAAMAAAAAAAAAAAMAAAAEAAAAAAAAAAADAAAABQAAAAIAAAAAAwAAAAYAAAABAAAAAAUAAAAHAAAABAAAAAAF",
        "AAAACAAAAAAAAAAACQAAAA4AAAABAAAAAAkAAAAPAAAABgAAAAAJAAAAEAAAAAYAAAAACQAAABEAAAAIAAAAAAwAAAAOAAAA",
        "CwAAAAANAAAAGAAAAAEAAAAAEAAAAAQAAAAAAAAAABAAAAAFAAAAAgAAAAAQAAAABgAAAAEAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAABAAAAAgAAAAUAAAAAAAAAAgAAAAAAAQAAAAAAAAMAAAATAAAACgAAAAAAAAABAAAABgAAAA4AAAAAAAEZAAAADgAA",
        "AAEAAAABAAAAFAAAAGcAAAAAAAEmAAAADwAAAAIAAAAAAAAAiwAAAAIAAAAAAAMCAAAAAAAAAAAAAAABAAAAAAAAAAEAAAAJ",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAP////8B",
        "AQEAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAoAAAACAAAABAAAAAAAAQAAAAAAAAAAAAAAAAIAAAAAAAAAAgAA",
        "AAAAAAAAAAAAAAADAAAAAAAAAAMAAAAAAAAAAAMAAAALAAAADgAAAJkBAAAAAAACAAAAAEjuAQAAAAACAAAACQAAAACkAQEA",
        "AAAACwAAAAAAAAAAmQEACwAAAAIAAAAASO4BAAAAAA0AAAACAAAAAIYAAQAAAAAPAAAAAQAAAACHAAECAAAAEAAAAAIAAAAA",
        "iQABAgAAABIAAAAEAAAAABQAAQQAAAAWAAAAAAAAAAASAAEFAAAAFgAAAAEAAAAAkAABBAAAABcAAAACAAAAAJAAAQQAAAAZ",
        "AAAAAgAAAACcAgECAAAAGwAAAAAAAAAApAEBAAAAABsAAAAAAAAAABsAAAAEAAUnAAAA7gEHAgAAAEjuAgEAAABJ7gIBAAAA",
        "Tu4CAgAAAF3uAgEAAABe7gEAAMNDX+4BAAAAAGDuAgEAAABh7gEAAFNEYu4BAAAAAAQABSgAAADuAQcKAAAASO4CAAAAAEnu",
        "AgEAAAAZAQIAAAAAEAEHBAAAAAwBBSkAAAAXAQgqAAAAEgEBAACAQXIBAQAAgL+GAQEAAAAAJQAEAAAA/yEBAnRoZ3cgAQEA",
        "AMhDIQECenNwbyABAQAAgEECAAAAAAAAAAEAAAAEAAAAEgECAAAAAAEAAAAIAAAAIAECAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAEAAAAAARAAAAAAAAEAAAALAAAADAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAAABASUAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AQEFAAABAgAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAwAAAA0AAAAJAAAAAQAAAxIAAAAWAAAADAAAAAEAAAMS",
        "AAAAFwAAAA0AAAABAAABAAAAAAAAAAAAAAAAAAAAAAEAAAAVAAAAAQAAAAEBAQAAAAABAAAAJAAAAHsAAAALAAAAAAABhgAA",
        "AAUAAAAAAAQBAAAAAQEBAAAAAAAAAQAAAAYAAABvcGVuZWQAAAAABAAAAAEACAsAAABzZngvYmVkLm1wMwgNAAAAc2Z4L2No",
        "aW1lLndhdggQAAAAc2Z4L2FtYmllbmNlLndhdgAAAAAAAAAAKwAAAAAAAAAXAAAAY29tLmFjbWUuYXVkaW8uZGlzcGF0Y2gD",
        "AAAAbmF2AgAAAGlkBQAAAHJvdXRlBgAAAHBhcmFtcwUAAABxdWVyeQcAAABlbnRyaWVzBAAAAG5leHQEAAAASG9tZQkAAABm",
        "b250LXNpemUEAAAAaG9tZQEAAAAvCgAAAHBsYXlfYXVkaW8DAAAAc3JjBgAAAHZvbHVtZQUAAABwaXRjaAQAAABsb29wCQAA",
        "AG51eC9hdWRpbwUAAABiZWdpbgsAAABzZngvYmVkLm1wMwMAAABjbWQKAAAAc3RvcF9hdWRpbwsAAABjdXN0b21fcGluZwMA",
        "AAB0YWcHAAAAcnVuX2NtZAUAAABjaGltZQ0AAABzZngvY2hpbWUud2F2CAAAAGFtYmllbmNlEAAAAHNmeC9hbWJpZW5jZS53",
        "YXYIAAAAc3RvcF9iZWQIAAAAc3RvcF9hbGwGAAAAZmluaXNoCwAAAGNsb3NlX3N0YWNrBAAAAHBpbmcCAAAAb2sIAAAAZGlz",
        "cGF0Y2gGAAAAb3BlbmVkBwAAAGF0IHJlc3QGAAAAY29sdW1uBAAAAHRleHQKAAAAQXVkaW8gVGVzdAYAAABTeXN0ZW2NAAAA",
        "NQEwSwIBAAAAAAAA8D8gMAMUAAAAAWZmZmZmZtY/CQQCAQkKBAA9AAAAAAwAAAAANQIAAAAAAAA1AzYAAAAABDBGAAAAAC4D",
        "AAAALAQAAAAHAAAAAAMaAAAAJC0QAAAAAxsAAAABMzMzMzMz6z8JAWZmZmZmZvI/CQQKBAA9AAAAACxlAAAARgAAAAAuEwAA",
        "ACwUAAAABwEAAAADHAAAACQtIQAAAAMdAAAAAQAAAAAAAOA/CQEAAAAAAADwPwkCAQkKBAA9AAAAACxlAAAARgAAAAAuJAAA",
        "ACwlAAAABwIAAAADHgAAACQtLQAAAAMUAAAACQoBAD0BAAAALGUAAABGAAAAAC4wAAAALDEAAAAHAwAAAAMfAAAAJC04AAAA",
        "BAoBAD0BAAAALGUAAABGAAAAAC47AAAALDwAAAAHBAAAAAMgAAAAJC1IAAAAAxsAAAABzczMzMzM7D8JBAQKBAA9AAAAADss",
        "ZQAAAEYAAAAALksAAAAsTAAAAAcFAAAAAyEAAAAkLVoAAAADGwAAAAHNzMzMzMzsPwkEBAoEAD0AAAAADAAAAAA1BDYAAAAA",
        "LGUAAABGAAAAAC5dAAAALF4AAAAHBgAAAAMiAAAAJC1lAAAAAyMAAAAKAQA9AgAAACxlAAAABDBGAAAAAC4DAAAALAQAAAAH",
        "BwAAAAMAAAAAJS0JAAAARCwKAAAAAgAwRgAAAAAuAwAAACwEAAAABwgAAAAwBDAJAAAAAwAAAAADAAAAAAMAAAAAAwAAAAAD",
        "AAAAAAMAAAAAAwAAAAADAAAAAAMAAAAA"
    ].joined()

    /// Nuxie delivery plan compiled with `nux build --platform nuxie` using
    /// `use audio from "nuxie/media"` + `media.lock` resolving to
    /// `.nuxie/media/ade453b6d5fc720acc24dd0602d5b5e086f56cb7c50190f4641a76d14014ce3a.mp3`:
    /// - `on opened`: `play_audio(src=crack.address, volume=0.9, pitch=1.05)` + pushes plain `Home()`
    /// - `cmd == "replay"`: `play_audio(src=crack.address, volume=0.75, loop=true)`
    /// - `cmd == "stop"`: `stop_audio(src=crack.address)`
    /// - `cmd == "finish"`: `play_audio(src=crack.address, volume=0.8)` + `exit`
    private static let falMediaAudioPath = ".nuxie/media/ade453b6d5fc720acc24dd0602d5b5e086f56cb7c50190f4641a76d14014ce3a.mp3"
    private static let falMediaAudioPlanBase64: String = [
        "UFJNUCwAAQAAAAAAAAABAAAAAAAAAAABEQAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAABwYAAAACAAAAAAkA",
        "AAAAAgkIAAAABwgAAAAEAAAAAAcMAAAAAAAAAAAJAQAAAAcMAAAAAQAAAAAHDQAAAAAAAAAABw0AAAAAAAAAAAcNAAAAAwAA",
        "AAAQAAAAAwAAAAMAAAAAAAAAAAMAAAAEAAAAAAAAAAADAAAABQAAAAIAAAAAAwAAAAYAAAABAAAAAAUAAAAHAAAABAAAAAAF",
        "AAAACAAAAAAAAAAABgAAAA0AAAABAAAAAAYAAAAOAAAAAAAAAAAKAAAAEAAAAAEAAAAACgAAABEAAAAHAAAAAAoAAAASAAAA",
        "BwAAAAAKAAAAEwAAAAkAAAAADQAAABAAAAAMAAAAABAAAAAEAAAAAAAAAAAQAAAABQAAAAIAAAAAEAAAAAYAAAABAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAQAAAAIAAAAFAAAAAAAAAAIAAAAAAAEAAAAAAAADAAAAFQAAAAsAAAAAAAAAAQAAAAYAAAAP",
        "AAAAAAABGAAAAA4AAAABAAAAAAAAABUAAAAxAAAAAAABHgAAAA8AAAABAAAAAAAAAFYAAAACAAAAAAADAQAAAAAAAAAAAAAA",
        "AQAAAAkAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAA",
        "/////wEBAQAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAACgAAAAIAAAAEAAAAAAABAAAAAAAAAAAAAAAAAgAAAAAA",
        "AAACAAAAAAAAAAAAAAAAAAMAAAAAAAAAAwAAAAAAAAAAAwAAAAsAAAAOAAAAmQEAAAAAAAIAAAAASO4BAAAAAAIAAAAJAAAA",
        "AKQBAQAAAAALAAAAAAAAAACZAQALAAAAAgAAAABI7gEAAAAADQAAAAIAAAAAhgABAAAAAA8AAAABAAAAAIcAAQIAAAAQAAAA",
        "AgAAAACJAAECAAAAEgAAAAQAAAAAFAABBAAAABYAAAAAAAAAABIAAQUAAAAWAAAAAQAAAACQAAEEAAAAFwAAAAIAAAAAkAAB",
        "BAAAABkAAAACAAAAAJwCAQIAAAAbAAAAAAAAAACkAQEAAAAAGwAAAAAAAAAAGwAAAAQABR8AAADuAQcCAAAASO4CAQAAAEnu",
        "AgEAAABO7gICAAAAXe4CAQAAAF7uAQAAw0Nf7gEAAAAAYO4CAQAAAGHuAQAAU0Ri7gEAAAAABAAFIAAAAO4BBwoAAABI7gIA",
        "AAAASe4CAQAAABkBAgAAAAAQAQcEAAAADAEFIQAAABcBCCIAAAASAQEAAIBBcgEBAACAv4YBAQAAAAAlAAQAAAD/IQECdGhn",
        "dyABAQAAyEMhAQJ6c3BvIAEBAACAQQIAAAAAAAAAAQAAAAQAAAASAQIAAAAAAQAAAAgAAAAgAQIAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAQAAAAABEAAAAAAAAQAAAAsAAAAMAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAQAAAAAAAAAAAAAAAAAA",
        "AAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAAEBHQAAAAABAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAABAQUAAAECAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAACAAAADwAAAAoAAAABAAADFAAAABcAAAANAAAA",
        "AQAAAxQAAAAAAAAAAAAAAAAAAAAAAAAAAQAAABYAAAABAAAAAQEBAAAAAAEAAAAcAAAARgAAAAsAAAAAAAFRAAAABQAAAAAA",
        "BAEAAAABAQEAAAAAAAABAAAABgAAAG9wZW5lZAAAAAACAAAAAQAIUQAAAC5udXhpZS9tZWRpYS9hZGU0NTNiNmQ1ZmM3MjBh",
        "Y2MyNGRkMDYwMmQ1YjVlMDg2ZjU2Y2I3YzUwMTkwZjQ2NDFhNzZkMTQwMTRjZTNhLm1wMwAAAAAAAAAAIwAAAAAAAAANAAAA",
        "ZXhwX2ZhbF9hdWRpbwMAAABuYXYCAAAAaWQFAAAAcm91dGUGAAAAcGFyYW1zBQAAAHF1ZXJ5BwAAAGVudHJpZXMEAAAAbmV4",
        "dAQAAABIb21lCQAAAGZvbnQtc2l6ZQQAAABob21lAQAAAC8HAAAAYWRkcmVzcwcAAABzZWNvbmRzCgAAAHBsYXlfYXVkaW8D",
        "AAAAc3JjBgAAAHZvbHVtZQUAAABwaXRjaAQAAABsb29wCQAAAG51eC9hdWRpbwUAAABiZWdpbgMAAABjbWQKAAAAc3RvcF9h",
        "dWRpbwcAAABydW5fY21kBgAAAHJlcGxheQQAAABzdG9wBgAAAGZpbmlzaAgAAABkaXNwYXRjaAYAAABvcGVuZWQHAAAAYXQg",
        "cmVzdAYAAABjb2x1bW4EAAAAdGV4dAkAAABGYWwgQXVkaW8GAAAAU3lzdGVtWAAAADUBMEsCAQAAAAAAAPA/IDAHAAAAABwA",
        "AAHNzMzMzMzsPwkBzczMzMzM8D8JBAoEAD0AAAAADAAAAAA1AgAAAAAAADUDNgAAAAAEMEYAAAAALgMAAAAsBAAAAAcBAAAA",
        "AxkAAAAkLREAAAAHAgAAABwAAAEAAAAAAADoPwkEAgEJCgQAPQAAAAAsLwAAAEYAAAAALhQAAAAsFQAAAAcDAAAAAxoAAAAk",
        "LR4AAAAHBAAAABwAAAkKAQA9AQAAACwvAAAARgAAAAAuIQAAACwiAAAABwUAAAADGwAAACQtLwAAAAcGAAAAHAAAAZqZmZmZ",
        "mek/CQQECgQAPQAAAAA7LC8AAAAEMEYAAAAALgMAAAAsBAAAAAcHAAAAAwAAAAAlLQkAAABELAoAAAACADBGAAAAAC4DAAAA",
        "LAQAAAAHCAAAADAEMAkAAAAGAgAAAANRAAAALm51eGllL21lZGlhL2FkZTQ1M2I2ZDVmYzcyMGFjYzI0ZGQwNjAyZDViNWUw",
        "ODZmNTZjYjdjNTAxOTBmNDY0MWE3NmQxNDAxNGNlM2EubXAzATMzMzMzM+s/AwAAAAAGAgAAAANRAAAALm51eGllL21lZGlh",
        "L2FkZTQ1M2I2ZDVmYzcyMGFjYzI0ZGQwNjAyZDViNWUwODZmNTZjYjdjNTAxOTBmNDY0MWE3NmQxNDAxNGNlM2EubXAzATMz",
        "MzMzM+s/AwAAAAAGAgAAAANRAAAALm51eGllL21lZGlhL2FkZTQ1M2I2ZDVmYzcyMGFjYzI0ZGQwNjAyZDViNWUwODZmNTZj",
        "YjdjNTAxOTBmNDY0MWE3NmQxNDAxNGNlM2EubXAzATMzMzMzM+s/AwAAAAAGAgAAAANRAAAALm51eGllL21lZGlhL2FkZTQ1",
        "M2I2ZDVmYzcyMGFjYzI0ZGQwNjAyZDViNWUwODZmNTZjYjdjNTAxOTBmNDY0MWE3NmQxNDAxNGNlM2EubXAzATMzMzMzM+s/",
        "AwAAAAADAAAAAA=="
    ].joined()

    /// Standalone Primer plan compiled with `nux build --standalone`:
    /// - `on opened`: starts 3 concurrent awaited client externs `fetch_a()`, `fetch_b()`, `fetch_c()`
    /// - Each mutation's `then` clause dispatches `play_audio` for `"sfx/a.wav"`, `"sfx/b.wav"`, `"sfx/c.wav"`
    ///   so all 3 replies can arrive in `mailbox` and execute as 3 separate `deliver(...)` calls inside ONE `frame(...)` turn.
    private static let multiReplyAudioPlanBase64: String = [
        "UFJNUCwAAQAAAAAAAAABAAAAAAAAAAABDwAAAAIHAAAAAAEAAAAACQEAAAAHAQAAAAAAAAAABwEAAAAAAAAAAAcBAAAAAAAA",
        "AAAHAQAAAAAAAAAAAwEJCAAAAAkAAAAABwEAAAAEAAAAAAcFAAAAAAAAAAAHBQAAAAAAAAAABwUAAAAAAAAAAAUAAAABAAAA",
        "AgAAAAAAAAAACwAAAAsAAAAHAAAAAAsAAAAMAAAACQAAAAALAAAADQAAAAkAAAAACwAAAA4AAAAKAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAEAAAACQAAAAYAAAAAAAAAAAAAAAAAAAAIAAAAAAABEAAAAAwAAAAAAAAAAAAAAAgAAAAIAAAA",
        "AAABEgAAAA0AAAAAAAAAAAAAABAAAAAIAAAAAAABFAAAAA4AAAAAAAAAAAAAABgAAAAIAAAAAAABAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAQEWAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAEAAAAAAAAAAAAEAAAABgAAAAMAAAABAQEAAAAAAQcAAAAEAAAAAQEBAAAAAAEIAAAABQAAAAEBAQAAAAABCgAAAAsAAAAB",
        "AAADDwAAAAMAAAADAAAAAQAAAAEBAQAAAAAAAAAAAAAAAAAABAAAAAEAAAABAQIAAAAAAAAAAAAAAAAAAAUAAAABAAAAAQED",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAABgAAAG9wZW5lZAAAAAADAAAACAkAAABzZngvYS53",
        "YXYICQAAAHNmeC9iLndhdggJAAAAc2Z4L2Mud2F2AAAAAAAAAAAXAAAAAAAAABkAAABjb20uYWNtZS5hdWRpby5tdWx0aXJl",
        "cGx5AgAAAG9rAwAAAG1fYQMAAABtX2IDAAAAbV9jBwAAAGZldGNoX2EHAAAAZmV0Y2hfYgcAAABmZXRjaF9jBQAAAGJlZ2lu",
        "CgAAAHBsYXlfYXVkaW8DAAAAc3JjBgAAAHZvbHVtZQUAAABwaXRjaAQAAABsb29wCQAAAG51eC9hdWRpbwYAAABwbGF5X2EJ",
        "AAAAc2Z4L2Eud2F2BgAAAHBsYXlfYgkAAABzZngvYi53YXYGAAAAcGxheV9jCQAAAHNmeC9jLndhdgYAAABvcGVuZWQgAAAA",
        "CgAAPgAAAAAAAAAACgAAPgEAAAABAAAACgAAPgIAAAACAAAABDADEQAAAAQEBAoEAD0DAAAABDADEwAAAAQEBAoEAD0DAAAA",
        "BDADFQAAAAQEBAoEAD0DAAAABDAAAAAA"
    ].joined()

    // MARK: - 1. Command Parsing & Owner ID Isolation

    func testParseNuxAudioCallsDefaultsClampingAndWildcardStop() {
        let callID = NuxMachineCallID(record: 1, generation: 1, counter: 1)

        // Full play_audio with clamping.
        let playCall = NuxMachineCall(
            id: callID,
            externName: "play_audio",
            library: "nux/audio",
            awaited: false,
            place: .client,
            arguments: [
                NuxMachineField(name: "src", value: .text(".nuxie/media/chime.mp3")),
                NuxMachineField(name: "volume", value: .number(4.0)),
                NuxMachineField(name: "pitch", value: .number(0.01)),
                NuxMachineField(name: "loop", value: .bool(true)),
            ]
        )
        XCTAssertEqual(
            Scene3dAudioCommand.parse(nuxAudioCall: playCall),
            Scene3dAudioCommand(
                action: .play,
                ownerId: Scene3dAudioPlayer.sessionAudioOwnerId,
                path: ".nuxie/media/chime.mp3",
                volume: 2.0,
                pitch: 0.1,
                looping: true
            )
        )

        // Defaults when optionals are `.nothing` or omitted.
        let defaultPlay = NuxMachineCall(
            id: callID,
            externName: "play_audio",
            library: "nux/audio",
            awaited: false,
            place: .client,
            arguments: [
                NuxMachineField(name: "src", value: .text("sfx/click.wav")),
                NuxMachineField(name: "volume", value: .nothing),
                NuxMachineField(name: "pitch", value: .number(.nan)),
                NuxMachineField(name: "loop", value: .nothing),
            ]
        )
        XCTAssertEqual(
            Scene3dAudioCommand.parse(nuxAudioCall: defaultPlay),
            Scene3dAudioCommand(
                action: .play,
                ownerId: 0,
                path: "sfx/click.wav",
                volume: 1.0,
                pitch: 1.0,
                looping: false
            )
        )

        // Empty or missing src on play_audio fails soft (`nil`).
        let emptySrcPlay = NuxMachineCall(
            id: callID,
            externName: "play_audio",
            library: "nux/audio",
            awaited: false,
            place: .client,
            arguments: [NuxMachineField(name: "src", value: .text(""))]
        )
        XCTAssertNil(Scene3dAudioCommand.parse(nuxAudioCall: emptySrcPlay))

        let missingSrcPlay = NuxMachineCall(
            id: callID,
            externName: "play_audio",
            library: "nux/audio",
            awaited: false,
            place: .client,
            arguments: []
        )
        XCTAssertNil(Scene3dAudioCommand.parse(nuxAudioCall: missingSrcPlay))

        // stop_audio(src) targets specific path; stop_audio() / none / "" produces wildcard (`path == ""`).
        let targetedStop = NuxMachineCall(
            id: callID,
            externName: "stop_audio",
            library: "nux/audio",
            awaited: false,
            place: .client,
            arguments: [NuxMachineField(name: "src", value: .text("sfx/bed.mp3"))]
        )
        XCTAssertEqual(
            Scene3dAudioCommand.parse(nuxAudioCall: targetedStop),
            Scene3dAudioCommand(action: .stop, ownerId: 0, path: "sfx/bed.mp3", volume: 0.0, pitch: 1.0, looping: false)
        )

        for emptyArgs in [[], [NuxMachineField(name: "src", value: .nothing)], [NuxMachineField(name: "src", value: .text(""))]] {
            let wildcardStop = NuxMachineCall(
                id: callID,
                externName: "stop_audio",
                library: "nux/audio",
                awaited: false,
                place: .client,
                arguments: emptyArgs
            )
            XCTAssertEqual(
                Scene3dAudioCommand.parse(nuxAudioCall: wildcardStop),
                Scene3dAudioCommand(action: .stop, ownerId: 0, path: "", volume: 0.0, pitch: 1.0, looping: false)
            )
        }

        // Unrelated libraries, server place, or awaited calls are never hijacked.
        XCTAssertNil(Scene3dAudioCommand.parse(nuxAudioCall: NuxMachineCall(
            id: callID, externName: "play_audio", library: "acme/audio", awaited: false, place: .client,
            arguments: [NuxMachineField(name: "src", value: .text("sfx/a.wav"))]
        )))
        XCTAssertNil(Scene3dAudioCommand.parse(nuxAudioCall: NuxMachineCall(
            id: callID, externName: "play_audio", library: "nux/audio", awaited: true, place: .client,
            arguments: [NuxMachineField(name: "src", value: .text("sfx/a.wav"))]
        )))
        XCTAssertNil(Scene3dAudioCommand.parse(nuxAudioCall: NuxMachineCall(
            id: callID, externName: "play_audio", library: "nux/audio", awaited: false, place: .server,
            arguments: [NuxMachineField(name: "src", value: .text("sfx/a.wav"))]
        )))

        // `<scene3d>` host commands MUST NOT spoof reserved `sessionAudioOwnerId == 0`.
        let spoofedScene3d = NuxieNativeHostCommand(
            name: "scene3d.audio",
            value: .object([
                NuxieNativeHostField(key: "action", value: .string("play")),
                NuxieNativeHostField(key: "path", value: .string("sfx/a.wav")),
                NuxieNativeHostField(key: "ownerId", value: .number(0)),
            ])
        )
        XCTAssertNil(Scene3dAudioCommand.parse(spoofedScene3d))
    }

    // MARK: - 2. Player Owner Isolation, Path Normalization & Finished One-Shot Drain

    func testPlayerOwnerIsolationWildcardStopAndNormalizedPaths() {
        let backend = MockAudioBackend()
        let player = Scene3dAudioPlayer(backend: backend)
        defer { player.dispose() }

        let bytes = Self.makePCM16MonoWAV(sampleCount: 128)
        player.registerClip(path: ".nuxie/media/ambience.mp3", bytes: bytes)
        player.registerClip(path: "sfx/chime.wav", bytes: bytes)

        // Play session loop via `./` prefix (normalizes while preserving `.nuxie/`),
        // session one-shot, and `<scene3d>` ownerId=1 voice on the same clip path.
        player.handle(Scene3dAudioCommand(
            action: .play, ownerId: Scene3dAudioPlayer.sessionAudioOwnerId,
            path: "./.nuxie/media/ambience.mp3", volume: 0.4, pitch: 1.0, looping: true
        ))
        player.handle(Scene3dAudioCommand(
            action: .play, ownerId: Scene3dAudioPlayer.sessionAudioOwnerId,
            path: "/sfx/chime.wav", volume: 0.9, pitch: 1.1, looping: false
        ))
        player.handle(Scene3dAudioCommand(
            action: .play, ownerId: 1,
            path: "sfx/chime.wav", volume: 0.7, pitch: 1.0, looping: true
        ))
        XCTAssertEqual(player.activeVoiceCount, 3)
        XCTAssertEqual(backend.snapshotStarted().map(\.path), [
            ".nuxie/media/ambience.mp3",
            "sfx/chime.wav",
            "sfx/chime.wav",
        ])

        // Targeted stop on session ambience stops ONLY id=1.
        player.handle(Scene3dAudioCommand(
            action: .stop, ownerId: Scene3dAudioPlayer.sessionAudioOwnerId,
            path: ".nuxie/media/ambience.mp3"
        ))
        XCTAssertEqual(backend.snapshotStoppedIds(), [1])
        XCTAssertEqual(player.activeVoiceCount, 2)

        // Wildcard stop on session owner stops remaining session voice (id=2)
        // WITHOUT touching `<scene3d>` ownerId=1 (id=3).
        player.handle(Scene3dAudioCommand(
            action: .stop, ownerId: Scene3dAudioPlayer.sessionAudioOwnerId,
            path: ""
        ))
        XCTAssertEqual(backend.snapshotStoppedIds(), [1, 2])
        XCTAssertEqual(player.activeVoiceCount, 1)
    }

    func testFinishPreservingSessionOneShotsRetainsUntilCompletionThenDisposesWithoutLeak() {
        let backend = MockAudioBackend()
        weak var weakPlayer: Scene3dAudioPlayer?

        do {
            let player = Scene3dAudioPlayer(oneShotDrainSafetyTimeout: 5.0, backend: backend)
            weakPlayer = player

            let bytes = Self.makePCM16MonoWAV(sampleCount: 128)
            player.registerClip(path: "sfx/loop.wav", bytes: bytes)
            player.registerClip(path: "sfx/one_shot.wav", bytes: bytes)

            // id=1: session loop, id=2: session one-shot, id=3: <scene3d> one-shot
            player.handle(Scene3dAudioCommand(action: .play, ownerId: 0, path: "sfx/loop.wav", looping: true))
            player.handle(Scene3dAudioCommand(action: .play, ownerId: 0, path: "sfx/one_shot.wav", looping: false))
            player.handle(Scene3dAudioCommand(action: .play, ownerId: 1, path: "sfx/one_shot.wav", looping: false))
            XCTAssertEqual(player.activeVoiceCount, 3)

            player.finishPreservingSessionOneShots()

            // Session loop (1) and <scene3d> voice (3) stop immediately; session one-shot (2) survives!
            XCTAssertEqual(Set(backend.snapshotStoppedIds()), [1, 3])
            XCTAssertFalse(backend.isDisposed)
            XCTAssertEqual(player.activeVoiceCount, 1)
            XCTAssertTrue(player.isRetainingForOneShotDrain)

            // Late plays after finishing are rejected cleanly.
            player.handle(Scene3dAudioCommand(action: .play, ownerId: 0, path: "sfx/one_shot.wav", looping: false))
            XCTAssertEqual(backend.snapshotStarted().count, 3)
        }

        // Player stays self-retained after caller drops its reference until one-shot finishes.
        XCTAssertNotNil(weakPlayer)
        XCTAssertFalse(backend.isDisposed)

        // Once the finishing one-shot completes naturally, backend disposes and player deallocates!
        backend.simulateEnded(id: 2)
        XCTAssertTrue(backend.isDisposed)
        XCTAssertNil(weakPlayer)
    }

    func testFinishPreservingSessionOneShotsSafetyTimeoutDisposesWithoutLeak() async throws {
        let backend = MockAudioBackend()
        weak var weakPlayer: Scene3dAudioPlayer?

        do {
            let player = Scene3dAudioPlayer(oneShotDrainSafetyTimeout: 0.06, backend: backend)
            weakPlayer = player
            let bytes = Self.makePCM16MonoWAV(sampleCount: 128)
            player.registerClip(path: "sfx/one_shot.wav", bytes: bytes)
            player.handle(Scene3dAudioCommand(action: .play, ownerId: 0, path: "sfx/one_shot.wav", looping: false))
            player.finishPreservingSessionOneShots()
            XCTAssertTrue(player.isRetainingForOneShotDrain)
        }

        XCTAssertNotNil(weakPlayer)
        let deadline = Date().addingTimeInterval(1.0)
        while !backend.isDisposed && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(backend.isDisposed)
        XCTAssertNil(weakPlayer)
    }

    // MARK: - 3. Real Compiled Plan in NuxMachineEdge (Zero `<scene3d>`)

    func testEdgeDispatchesCompiledNuxAudioWithoutScene3dIsolatesOwnersAndNeverLeaksExterns() async throws {
        let planBytes = try XCTUnwrap(Data(base64Encoded: Self.standaloneAudioPlanBase64))
        let session = try NuxMachineSession(standalonePlan: planBytes)
        let sceneAssets = try session.sceneAssets()
        XCTAssertTrue(sceneAssets.contains(.audio(path: "sfx/bed.mp3")))
        XCTAssertTrue(sceneAssets.contains(.audio(path: "sfx/chime.wav")))
        XCTAssertTrue(sceneAssets.contains(.audio(path: "sfx/ambience.wav")))
        XCTAssertFalse(sceneAssets.contains(where: { if case .script = $0 { return true }; return false }))

        let wav = Self.makePCM16MonoWAV(sampleCount: 512)
        let mp3 = Self.makeMP3SyncStub()
        let backend = MockAudioBackend()
        let audioPlayer = Scene3dAudioPlayer(backend: backend)
        let rejectingStore = RejectingStore()
        let callRecorder = CallRecorder()

        let edge = NuxMachineEdge(
            session: session,
            store: rejectingStore,
            bytes: StaticByteSource(payloads: [
                "sfx/bed.mp3": mp3,
                "sfx/chime.wav": wav,
                "sfx/ambience.wav": wav,
            ]),
            callHandler: { call in
                callRecorder.record(library: call.library, name: call.externName)
                return Task { .answer([]) }
            },
            scene3dAudio: audioPlayer,
            onReport: { _ in }
        )

        var now: Int64 = 10_000
        await edge.start(event: "opened", now: now)
        // Cold async byte source: assets arrive and settle on the next frame,
        // opening the plain Primer screen AND flushing the `on opened` play_audio!
        await edge.assetsAnswered()
        _ = await edge.frame(elapsedSeconds: 0, now: now)
        await audioPlayer.waitForPendingProcessorSyncsForTesting()

        let edgeFaultAfterOpen = await edge.fault
        XCTAssertNil(edgeFaultAfterOpen)
        let startedAfterOpen = backend.snapshotStarted()
        XCTAssertEqual(startedAfterOpen.count, 1)
        XCTAssertEqual(startedAfterOpen.first?.path, "sfx/bed.mp3")
        XCTAssertEqual(startedAfterOpen.first?.volume ?? 0, 0.35, accuracy: 0.001)
        XCTAssertEqual(startedAfterOpen.first?.looping, true)

        // Start a concurrent `<scene3d>` voice on ownerId=1 to verify isolation.
        audioPlayer.handle(Scene3dAudioCommand(
            action: .play, ownerId: 1, path: "sfx/chime.wav", volume: 0.6, pitch: 1.0, looping: true
        ))
        XCTAssertEqual(audioPlayer.activeVoiceCount, 2) // id=1 (bed, owner 0), id=2 (scene3d, owner 1)

        // Trigger one-shot `play_audio(src="sfx/chime.wav", volume=0.85, pitch=1.15)`.
        now += 100
        try await edge.setResourceJSON(name: "cmd", json: "\"chime\"", now: now)
        await audioPlayer.waitForPendingProcessorSyncsForTesting()
        XCTAssertEqual(backend.snapshotStarted().count, 3)
        let chimeVoice = backend.snapshotStarted()[2]
        XCTAssertEqual(chimeVoice.path, "sfx/chime.wav")
        XCTAssertEqual(chimeVoice.volume, 0.85, accuracy: 0.001)
        XCTAssertEqual(chimeVoice.pitch, 1.15, accuracy: 0.001)
        XCTAssertFalse(chimeVoice.looping)

        // Targeted `stop_audio(src="sfx/bed.mp3")` stops ONLY id=1 (leaving scene3d id=2 and chime id=3).
        now += 100
        try await edge.setResourceJSON(name: "cmd", json: "\"stop_bed\"", now: now)
        await audioPlayer.waitForPendingProcessorSyncsForTesting()
        XCTAssertEqual(backend.snapshotStoppedIds(), [1])
        XCTAssertEqual(audioPlayer.activeVoiceCount, 2)

        // Start another session loop and then wildcard `stop_audio()`:
        // stops all session-owner voices (id=3 chime, id=4 ambience) while keeping `<scene3d>` id=2!
        now += 100
        try await edge.setResourceJSON(name: "cmd", json: "\"ambience\"", now: now)
        await audioPlayer.waitForPendingProcessorSyncsForTesting()
        XCTAssertEqual(audioPlayer.activeVoiceCount, 3)

        now += 100
        try await edge.setResourceJSON(name: "cmd", json: "\"stop_all\"", now: now)
        await audioPlayer.waitForPendingProcessorSyncsForTesting()
        XCTAssertEqual(Set(backend.snapshotStoppedIds()), [1, 3, 4])
        XCTAssertEqual(audioPlayer.activeVoiceCount, 1, "<scene3d> ownerId=1 voice must survive session wildcard stop_audio()")

        // Non-`nux/audio` client send (`custom_ping`) still reaches `callHandler`,
        // while ZERO `nux/audio` calls ever leaked to `callHandler` or `store`.
        now += 100
        try await edge.setResourceJSON(name: "cmd", json: "\"ping\"", now: now)
        let recorded = callRecorder.snapshot()
        XCTAssertEqual(recorded.count, 1)
        XCTAssertNil(recorded.first?.library)
        XCTAssertEqual(recorded.first?.name, "custom_ping")
        XCTAssertTrue(rejectingStore.snapshotCalls().isEmpty)
        let finalFault = await edge.fault
        XCTAssertNil(finalFault)

        try await edge.close(reason: .cancelled)
        await audioPlayer.waitForPendingProcessorSyncsForTesting()
        XCTAssertTrue(backend.isDisposed)
    }

    func testFalMediaNuxAudioNormalExitPreservesOneShotWhileExplicitDismissStopsAll() async throws {
        let planBytes = try XCTUnwrap(Data(base64Encoded: Self.falMediaAudioPlanBase64))
        let mp3Bytes = Self.makeMP3SyncStub(frames: 2)

        // Part 1: Normal `exit` stops looping Fal clip while preserving finishing one-shot across `close(reason: .finished)`.
        do {
            let backend = MockAudioBackend()
            let audioPlayer = Scene3dAudioPlayer(oneShotDrainSafetyTimeout: 5.0, backend: backend)
            let session = try NuxMachineSession(plan: planBytes)
            let edge = NuxMachineEdge(
                session: session,
                store: RejectingStore(),
                bytes: StaticByteSource(payloads: [Self.falMediaAudioPath: mp3Bytes], allowSyncCache: true),
                scene3dAudio: audioPlayer,
                onReport: { _ in }
            )

            var now: Int64 = 20_000
            await edge.start(event: "opened", now: now)
            _ = await edge.frame(elapsedSeconds: 0, now: now)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()

            // Warm sync cache played the opening one-shot immediately on start (id=1).
            XCTAssertEqual(backend.snapshotStarted().count, 1)
            XCTAssertEqual(backend.snapshotStarted()[0].path, Self.falMediaAudioPath)
            XCTAssertEqual(backend.snapshotStarted()[0].volume, 0.9, accuracy: 0.001)
            XCTAssertEqual(backend.snapshotStarted()[0].pitch, 1.05, accuracy: 0.001)
            XCTAssertFalse(backend.snapshotStarted()[0].looping)
            backend.simulateEnded(id: 1)

            // Start looping Fal clip (id=2).
            now += 100
            try await edge.setResourceJSON(name: "cmd", json: "\"replay\"", now: now)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertEqual(backend.snapshotStarted().count, 2)
            XCTAssertTrue(backend.snapshotStarted()[1].looping)

            // Trigger `finish`: plays one-shot (id=3) then `exit` (synthesized dismiss + end(.exited)).
            now += 100
            try await edge.setResourceJSON(name: "cmd", json: "\"finish\"", now: now)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertEqual(backend.snapshotStarted().count, 3)
            XCTAssertFalse(backend.snapshotStarted()[2].looping)
            // Loop (id=2) stopped immediately on exit; finishing one-shot (id=3) stays active!
            XCTAssertEqual(backend.snapshotStoppedIds(), [2])
            XCTAssertEqual(audioPlayer.activeVoiceCount, 1)

            // Closing edge with `.finished` preserves finishing one-shot until natural completion.
            try await edge.close(reason: .finished)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertFalse(backend.isDisposed)
            XCTAssertEqual(audioPlayer.activeVoiceCount, 1)
            XCTAssertTrue(audioPlayer.isRetainingForOneShotDrain)

            backend.simulateEnded(id: 3)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertTrue(backend.isDisposed)
            XCTAssertEqual(audioPlayer.activeVoiceCount, 0)
        }

        // Part 2: Explicit `close(reason: .dismissed)` stops BOTH loops and one-shots immediately.
        do {
            let backend = MockAudioBackend()
            let audioPlayer = Scene3dAudioPlayer(backend: backend)
            let session = try NuxMachineSession(plan: planBytes)
            let edge = NuxMachineEdge(
                session: session,
                store: RejectingStore(),
                bytes: StaticByteSource(payloads: [Self.falMediaAudioPath: mp3Bytes], allowSyncCache: true),
                scene3dAudio: audioPlayer,
                onReport: { _ in }
            )

            let now: Int64 = 30_000
            await edge.start(event: "opened", now: now)
            _ = await edge.frame(elapsedSeconds: 0, now: now)
            try await edge.setResourceJSON(name: "cmd", json: "\"replay\"", now: now + 100)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertEqual(audioPlayer.activeVoiceCount, 2) // id=1 one-shot, id=2 loop

            try await edge.close(reason: .dismissed)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertTrue(backend.isDisposed)
            XCTAssertEqual(Set(backend.snapshotStoppedIds()), [1, 2])
            XCTAssertEqual(audioPlayer.activeVoiceCount, 0)
            XCTAssertFalse(audioPlayer.isRetainingForOneShotDrain)
        }
    }

    func testStopAudioBeforeAsyncClipArrivesCancelsPendingOnOpenedPlayback() async throws {
        let planBytes = try XCTUnwrap(Data(base64Encoded: Self.standaloneAudioPlanBase64))
        let wav = Self.makePCM16MonoWAV(sampleCount: 256)
        let mp3 = Self.makeMP3SyncStub()
        let gatedBytes = GatedByteSource(payloads: [
            "sfx/bed.mp3": mp3,
            "sfx/chime.wav": wav,
            "sfx/ambience.wav": wav,
        ])
        let backend = MockAudioBackend()
        let audioPlayer = Scene3dAudioPlayer(backend: backend)
        let session = try NuxMachineSession(standalonePlan: planBytes)
        let edge = NuxMachineEdge(
            session: session,
            store: RejectingStore(),
            bytes: gatedBytes,
            scene3dAudio: audioPlayer,
            onReport: { _ in }
        )

        let now: Int64 = 40_000
        await edge.start(event: "opened", now: now)
        // Before `sfx/bed.mp3` finishes downloading, issue `stop_audio(src="sfx/bed.mp3")`.
        try await edge.setResourceJSON(name: "cmd", json: "\"stop_bed\"", now: now + 50)

        gatedBytes.releaseAll()
        await edge.assetsAnswered()
        _ = await edge.frame(elapsedSeconds: 0, now: now + 100)
        await audioPlayer.waitForPendingProcessorSyncsForTesting()

        XCTAssertTrue(backend.snapshotStarted().isEmpty, "Cancelled pending on-opened play must never start once bytes arrive")
        let fault = await edge.fault
        XCTAssertNil(fault)
        try await edge.close(reason: .cancelled)
    }

    func testNewerLoopSupersedesPendingLoopAfterAssetArrivalAndOffTurnStartupDoesNotBlockEdge() async throws {
        // 1. Pending loop supersession: `on opened` queues looping `sfx/bed.mp3` (vol 0.35);
        //    bytes arrive in `supplied`, then before the settle frame a newer loop for the
        //    same path starts — `flushPendingSessionAudioPlays` must NOT overwrite it with
        //    the stale pending loop!
        do {
            let planBytes = try XCTUnwrap(Data(base64Encoded: Self.falMediaAudioPlanBase64))
            let mp3Bytes = Self.makeMP3SyncStub(frames: 2)
            let gatedBytes = GatedByteSource(payloads: [Self.falMediaAudioPath: mp3Bytes])
            let backend = MockAudioBackend()
            let audioPlayer = Scene3dAudioPlayer(backend: backend)
            let session = try NuxMachineSession(plan: planBytes)
            let edge = NuxMachineEdge(
                session: session,
                store: RejectingStore(),
                bytes: gatedBytes,
                scene3dAudio: audioPlayer,
                onReport: { _ in }
            )

            let now: Int64 = 45_000
            await edge.start(event: "opened", now: now)
            // Queue a looping play while bytes are still in flight (vol=0.75, loop=true),
            // then reset the task key (`"noop"`) while bytes are still gated so both the
            // opening one-shot and the pending loop remain queued in `pendingSessionAudioPlays`.
            try await edge.setResourceJSON(name: "cmd", json: "\"replay\"", now: now + 10)
            try await edge.setResourceJSON(name: "cmd", json: "\"noop\"", now: now + 20)
            // Release bytes so `supplied` is populated via `assetArrived`, WITHOUT running `sync()` or `frame()` yet.
            gatedBytes.releaseAll()
            await edge.assetsAnswered()

            // Before `settleAssets()` runs, trigger a newer `replay` (loop=true) WITHOUT
            // calling `stop_audio`: it starts immediately via `supplied` and must supersede
            // the stale pending loop so `sync()` does NOT replay it a second time (while
            // preserving the earlier `on opened` one-shot in chronological order).
            try await edge.setResourceJSON(name: "cmd", json: "\"replay\"", now: now + 30)
            _ = await edge.frame(elapsedSeconds: 0, now: now + 40)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()

            let startedAll = backend.snapshotStarted()
            let startedLoops = startedAll.filter(\.looping)
            let startedOneShots = startedAll.filter { !$0.looping }
            XCTAssertEqual(startedOneShots.count, 1, "Earlier pending on-opened one-shot must still flush once")
            XCTAssertEqual(startedLoops.count, 1, "Superseded pending loop must not overwrite or duplicate newer loop")
            XCTAssertEqual(startedAll.first?.looping, false, "Earlier one-shot must precede newer loop")
            XCTAssertEqual(audioPlayer.activeVoiceCount, 2)
            try await edge.close(reason: .cancelled)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
        }

        // 2. Non-blocking off-turn audio startup: a slow/blocking `backend.startVoice` on
        //    `reconcilerQueue` must NOT block `NuxMachineEdge`'s serial actor turn!
        do {
            final class BlockingStartBackend: Scene3dAudioBackend, @unchecked Sendable {
                let startEntered = DispatchSemaphore(value: 0)
                let allowStartFinish = DispatchSemaphore(value: 0)
                private let lock = NSLock()
                private(set) var startedPaths: [String] = []
                private(set) var disposed = false

                func startVoice(
                    id: UInt64,
                    path: String,
                    bytes: Data,
                    volume: Float,
                    pitch: Float,
                    looping: Bool,
                    muted: Bool,
                    paused: Bool,
                    onEnded: @escaping @Sendable (UInt64) -> Void
                ) -> Bool {
                    startEntered.signal()
                    _ = allowStartFinish.wait(timeout: .now() + 5.0)
                    lock.withLock { startedPaths.append(path) }
                    return true
                }

                func stopVoice(id: UInt64) {}
                func setMuted(_ muted: Bool) {}
                func setPaused(_ paused: Bool) {}
                func invalidateClip(path: String) {}
                func dispose() { lock.withLock { disposed = true } }
                var isDisposed: Bool { lock.withLock { disposed } }
                func snapshotStartedPaths() -> [String] { lock.withLock { startedPaths } }
            }

            let planBytes = try XCTUnwrap(Data(base64Encoded: Self.falMediaAudioPlanBase64))
            let mp3Bytes = Self.makeMP3SyncStub(frames: 2)
            let blockingBackend = BlockingStartBackend()
            let audioPlayer = Scene3dAudioPlayer(backend: blockingBackend)
            let session = try NuxMachineSession(plan: planBytes)
            let edge = NuxMachineEdge(
                session: session,
                store: RejectingStore(),
                bytes: StaticByteSource(payloads: [Self.falMediaAudioPath: mp3Bytes], allowSyncCache: true),
                scene3dAudio: audioPlayer,
                onReport: { _ in }
            )

            let now: Int64 = 48_000
            await edge.start(event: "opened", now: now)
            // `edge.start` returned immediately while `backend.startVoice` is STILL blocked on `reconcilerQueue`!
            XCTAssertEqual(blockingBackend.startEntered.wait(timeout: .now() + 2.0), .success)
            let shownWhileBlocked = await edge.shown
            XCTAssertNotNil(shownWhileBlocked, "Edge turns must remain responsive while cold audio decoding runs off-turn")
            let faultWhileBlocked = await edge.fault
            XCTAssertNil(faultWhileBlocked)

            blockingBackend.allowStartFinish.signal()
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertEqual(blockingBackend.snapshotStartedPaths(), [Self.falMediaAudioPath])
            try await edge.close(reason: .cancelled)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertTrue(blockingBackend.isDisposed)
        }
    }

    func testAudioCacheReadsShareSyncTurnByteBudgetWithSync() async throws {
        final class CostTrackingByteSource: NuxMachineByteSource, @unchecked Sendable {
            private let lock = NSLock()
            let payloads: [String: Data]
            let failedVerificationCost: Int
            private(set) var syncLookups: [(path: String, maxBytes: Int)] = []

            init(payloads: [String: Data], failedVerificationCost: Int) {
                self.payloads = payloads
                self.failedVerificationCost = failedVerificationCost
            }

            func bytes(for path: String) async throws -> Data {
                guard let data = payloads[path] else {
                    throw NuxMachineByteSourceFault.noFile(path)
                }
                return data
            }

            func cachedBytesSyncWithCost(for path: String, maxBytes: Int) -> (data: Data?, bytesRead: Int) {
                lock.withLock {
                    syncLookups.append((path, maxBytes))
                }
                // Simulate a failed verification consuming the full remaining turn budget!
                return (nil, min(maxBytes, failedVerificationCost))
            }

            func snapshotSyncLookups() -> [(path: String, maxBytes: Int)] {
                lock.withLock { syncLookups }
            }
        }

        let planBytes = try XCTUnwrap(Data(base64Encoded: Self.standaloneAudioPlanBase64))
        let wav = Self.makePCM16MonoWAV(sampleCount: 256)
        let mp3 = Self.makeMP3SyncStub()
        let source = CostTrackingByteSource(
            payloads: [
                "sfx/bed.mp3": mp3,
                "sfx/chime.wav": wav,
                "sfx/ambience.wav": wav,
            ],
            failedVerificationCost: NuxMachineEdge.maxSyncAssetBytes
        )
        let backend = MockAudioBackend()
        let audioPlayer = Scene3dAudioPlayer(backend: backend)
        let session = try NuxMachineSession(standalonePlan: planBytes)
        let edge = NuxMachineEdge(
            session: session,
            store: RejectingStore(),
            bytes: source,
            scene3dAudio: audioPlayer,
            onReport: { _ in }
        )

        await edge.start(event: "opened", now: 49_000)
        // `on opened` audio lookup consumed 2 MiB (leaving 2 MiB for `sync()`), so across the
        // entire delivery turn total synchronous budget reads must never exceed `maxSyncTurnBytes` (4 MiB).
        let totalMaxRequested = source.snapshotSyncLookups().reduce(0) { $0 + $1.maxBytes }
        XCTAssertLessThanOrEqual(
            totalMaxRequested,
            NuxMachineEdge.maxSyncTurnBytes,
            "Combined audio + sync cache reads must share the 4 MiB turn cap: \(source.snapshotSyncLookups())"
        )
        await edge.assetsAnswered()
        _ = await edge.frame(elapsedSeconds: 0, now: 49_016)
        await audioPlayer.waitForPendingProcessorSyncsForTesting()
        XCTAssertEqual(backend.snapshotStarted().count, 1)
        try await edge.close(reason: .cancelled)
        await audioPlayer.waitForPendingProcessorSyncsForTesting()
    }

    func testEdgeFailsSoftOnCorruptAndMissingClipsAndDecodesRealWAV() async throws {
        let planBytes = try XCTUnwrap(Data(base64Encoded: Self.standaloneAudioPlanBase64))
        let wav = Self.makePCM16MonoWAV(sampleCount: 5_292)
        // Corrupt MP3 bytes for `sfx/bed.mp3` MUST fail soft on real AVAudioFile decode without faulting the edge.
        let corruptMp3 = Data([0x00, 0xFF, 0x13, 0x37, 0xDE, 0xAD, 0xBE, 0xEF])

        // Verify our generated WAV fixture genuinely decodes via CoreAudio AVAudioFile.
        let tempWav = FileManager.default.temporaryDirectory
            .appendingPathComponent("nux-audio-verify-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempWav) }
        try wav.write(to: tempWav, options: .atomic)
        let audioFile = try AVAudioFile(forReading: tempWav)
        XCTAssertEqual(audioFile.length, 5_292)

        // 1. Real default AVAudioEngine backend rejects corrupt `sfx/bed.mp3` and missing clips cleanly without faulting.
        do {
            let realPlayer = Scene3dAudioPlayer()
            let session = try NuxMachineSession(standalonePlan: planBytes)
            let edge = NuxMachineEdge(
                session: session,
                store: RejectingStore(),
                bytes: StaticByteSource(payloads: [
                    "sfx/bed.mp3": corruptMp3,
                    "sfx/chime.wav": wav,
                    "sfx/ambience.wav": wav,
                ]),
                scene3dAudio: realPlayer,
                onReport: { _ in }
            )

            let now: Int64 = 50_000
            await edge.start(event: "opened", now: now)
            await edge.assetsAnswered()
            _ = await edge.frame(elapsedSeconds: 0, now: now)
            await realPlayer.waitForPendingProcessorSyncsForTesting()

            let faultAfterCorrupt = await edge.fault
            XCTAssertNil(faultAfterCorrupt)
            XCTAssertEqual(realPlayer.activeVoiceCount, 0)

            // Missing clip directly on real backend also fails soft.
            realPlayer.handle(Scene3dAudioCommand(
                action: .play,
                ownerId: Scene3dAudioPlayer.sessionAudioOwnerId,
                path: "sfx/does_not_exist.wav"
            ))
            XCTAssertEqual(realPlayer.activeVoiceCount, 0)

            try await edge.close(reason: .cancelled)
            await realPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertEqual(realPlayer.activeVoiceCount, 0)
        }

        // 2. When one clip fails backend decode (`sfx/bed.mp3`), subsequent valid clips still play cleanly without faulting.
        do {
            let backend = MockAudioBackend(failStartPaths: ["sfx/bed.mp3"])
            let audioPlayer = Scene3dAudioPlayer(backend: backend)
            let session = try NuxMachineSession(standalonePlan: planBytes)
            let edge = NuxMachineEdge(
                session: session,
                store: RejectingStore(),
                bytes: StaticByteSource(payloads: [
                    "sfx/bed.mp3": corruptMp3,
                    "sfx/chime.wav": wav,
                    "sfx/ambience.wav": wav,
                ]),
                scene3dAudio: audioPlayer,
                onReport: { _ in }
            )

            var now: Int64 = 55_000
            await edge.start(event: "opened", now: now)
            await edge.assetsAnswered()
            _ = await edge.frame(elapsedSeconds: 0, now: now)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            let faultAfterFail = await edge.fault
            XCTAssertNil(faultAfterFail)
            XCTAssertEqual(audioPlayer.activeVoiceCount, 0)

            now += 100
            try await edge.setResourceJSON(name: "cmd", json: "\"ambience\"", now: now)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertEqual(audioPlayer.activeVoiceCount, 1)

            now += 100
            try await edge.setResourceJSON(name: "cmd", json: "\"chime\"", now: now)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertEqual(audioPlayer.activeVoiceCount, 2)

            now += 100
            try await edge.setResourceJSON(name: "cmd", json: "\"stop_all\"", now: now)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertEqual(audioPlayer.activeVoiceCount, 0)

            try await edge.close(reason: .cancelled)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertTrue(backend.isDisposed)
        }
    }

    func testReconcilerActiveStopOwnerAndFinishPreservingOneShotsConvergeWithoutLeak() async throws {
        final class BlockingResumeBackend: Scene3dAudioBackend, @unchecked Sendable {
            private let lock = NSLock()
            private var blockedOnce = false
            let preclaimEntered = DispatchSemaphore(value: 0)
            let allowPreclaimFinish = DispatchSemaphore(value: 0)
            private(set) var startedIds: [UInt64] = []
            private(set) var stoppedIds: [UInt64] = []
            private(set) var disposed = false
            private var callbacks: [UInt64: @Sendable (UInt64) -> Void] = [:]

            func prepareAudioSessionForPlayback(forResume: Bool) -> Bool {
                if forResume {
                    let shouldBlock: Bool = lock.withLock {
                        guard !blockedOnce else { return false }
                        blockedOnce = true
                        return true
                    }
                    if shouldBlock {
                        preclaimEntered.signal()
                        _ = allowPreclaimFinish.wait(timeout: .now() + 5.0)
                    }
                }
                return true
            }

            func startVoice(
                id: UInt64,
                path: String,
                bytes: Data,
                volume: Float,
                pitch: Float,
                looping: Bool,
                muted: Bool,
                paused: Bool,
                onEnded: @escaping @Sendable (UInt64) -> Void
            ) -> Bool {
                lock.withLock {
                    startedIds.append(id)
                    callbacks[id] = onEnded
                    return true
                }
            }

            func stopVoice(id: UInt64) {
                lock.withLock {
                    stoppedIds.append(id)
                    callbacks.removeValue(forKey: id)
                }
            }

            func setMuted(_ muted: Bool) {}
            func setPaused(_ paused: Bool) {}
            func invalidateClip(path: String) {}

            func dispose() {
                lock.withLock {
                    disposed = true
                    callbacks.removeAll()
                }
            }

            func simulateEnded(id: UInt64) {
                let cb: (@Sendable (UInt64) -> Void)? = lock.withLock {
                    callbacks.removeValue(forKey: id)
                }
                cb?(id)
            }

            var isDisposed: Bool { lock.withLock { disposed } }
            func snapshotStartedIds() -> [UInt64] { lock.withLock { startedIds } }
            func snapshotStoppedIds() -> [UInt64] { lock.withLock { stoppedIds } }
        }

        let backend = BlockingResumeBackend()
        weak var weakPlayer: Scene3dAudioPlayer?

        do {
            let player = Scene3dAudioPlayer(oneShotDrainSafetyTimeout: 5.0, backend: backend)
            weakPlayer = player
            let wav = Self.makePCM16MonoWAV(sampleCount: 128)
            player.registerClip(path: "sfx/loop.wav", bytes: wav)
            player.registerClip(path: "sfx/shot.wav", bytes: wav)

            // Pause, start one loop while paused, then begin async resume so `reconcilerActive == true`.
            player.setPaused(true)
            player.handle(Scene3dAudioCommand(action: .play, ownerId: 0, path: "sfx/loop.wav", looping: true))
            XCTAssertEqual(backend.snapshotStartedIds(), [1])

            let resumeTask = Task {
                await player.setPausedAsync(false)
            }
            XCTAssertEqual(backend.preclaimEntered.wait(timeout: .now() + 2.0), .success)

            // While reconciler is blocked in `prepareAudioSessionForPlayback`, queue a session one-shot (id=2),
            // a `<scene3d>` voice (id=3), and then call `finishPreservingSessionOneShots()`.
            player.handle(Scene3dAudioCommand(action: .play, ownerId: 0, path: "sfx/shot.wav", looping: false))
            player.handle(Scene3dAudioCommand(action: .play, ownerId: 1, path: "sfx/shot.wav", looping: false))
            player.finishPreservingSessionOneShots()

            backend.allowPreclaimFinish.signal()
            await resumeTask.value
            await player.waitForPendingProcessorSyncsForTesting()

            // Loop (1) was stopped, `<scene3d>` (3) was never started, and surviving session one-shot (2) started cleanly!
            XCTAssertTrue(backend.snapshotStoppedIds().contains(1))
            XCTAssertEqual(backend.snapshotStartedIds(), [1, 2])
            XCTAssertEqual(player.activeVoiceCount, 1)
            XCTAssertFalse(backend.isDisposed)
            XCTAssertTrue(player.isRetainingForOneShotDrain)
        }

        XCTAssertNotNil(weakPlayer)
        backend.simulateEnded(id: 2)
        let deadline = Date().addingTimeInterval(1.0)
        while !backend.isDisposed && Date() < deadline {
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertTrue(backend.isDisposed)
        XCTAssertNil(weakPlayer)
    }

    func testColdNonBlockingStartPredecodesAndPreclaimsAmbientBeforeStartVoiceAndFailsSoftOnPreclaimFailure() async throws {
        final class PreclaimOrderBackend: Scene3dAudioBackend, @unchecked Sendable {
            private let lock = NSLock()
            private let preclaimSucceeds: Bool
            private var claimed = false
            private(set) var events: [String] = []
            private(set) var startedIds: [UInt64] = []

            init(preclaimSucceeds: Bool) {
                self.preclaimSucceeds = preclaimSucceeds
            }

            var hasActiveAudioSessionClaim: Bool {
                lock.withLock { claimed }
            }

            func predecodeClip(path: String, bytes: Data) -> Bool {
                lock.withLock {
                    events.append("predecode:\(path)")
                    return true
                }
            }

            func prepareAudioSessionForPlayback(forResume: Bool) -> Bool {
                lock.withLock {
                    events.append("preclaim(forResume:\(forResume))")
                    if preclaimSucceeds {
                        claimed = true
                    }
                    return preclaimSucceeds
                }
            }

            func reconcileAudioSessionClaim() {
                lock.withLock {
                    events.append("reconcileClaim")
                    claimed = false
                }
            }

            func startVoice(
                id: UInt64,
                path: String,
                bytes: Data,
                volume: Float,
                pitch: Float,
                looping: Bool,
                muted: Bool,
                paused: Bool,
                onEnded: @escaping @Sendable (UInt64) -> Void
            ) -> Bool {
                lock.withLock {
                    events.append("startVoice:\(id)")
                    startedIds.append(id)
                    return true
                }
            }

            func stopVoice(id: UInt64) {}
            func setMuted(_ muted: Bool) {}
            func setPaused(_ paused: Bool) {}
            func invalidateClip(path: String) {}
            func dispose() {}

            func snapshotEvents() -> [String] { lock.withLock { events } }
            func snapshotStartedIds() -> [UInt64] { lock.withLock { startedIds } }
        }

        let wav = Self.makePCM16MonoWAV(sampleCount: 128)

        // Part A: Cold declarative start predecodes, synchronously claims `.ambient`, then starts voice.
        do {
            let backend = PreclaimOrderBackend(preclaimSucceeds: true)
            let player = Scene3dAudioPlayer(backend: backend)
            defer { player.dispose() }
            player.registerClip(path: "sfx/chime.wav", bytes: wav)
            player.handleNonBlocking(Scene3dAudioCommand(
                action: .play,
                ownerId: Scene3dAudioPlayer.sessionAudioOwnerId,
                path: "sfx/chime.wav"
            ))
            await player.waitForPendingProcessorSyncsForTesting()

            XCTAssertEqual(backend.snapshotEvents(), [
                "predecode:sfx/chime.wav",
                "preclaim(forResume:false)",
                "startVoice:1",
            ])
            XCTAssertEqual(backend.snapshotStartedIds(), [1])
            XCTAssertEqual(player.activeVoiceCount, 1)
        }

        // Part B: If `.ambient` session preclaim fails, fail soft without starting AVAudioEngine
        // under `.soloAmbient` (never interrupting host audio).
        do {
            let backend = PreclaimOrderBackend(preclaimSucceeds: false)
            let player = Scene3dAudioPlayer(backend: backend)
            defer { player.dispose() }
            player.registerClip(path: "sfx/chime.wav", bytes: wav)
            player.handleNonBlocking(Scene3dAudioCommand(
                action: .play,
                ownerId: Scene3dAudioPlayer.sessionAudioOwnerId,
                path: "sfx/chime.wav"
            ))
            await player.waitForPendingProcessorSyncsForTesting()

            XCTAssertEqual(backend.snapshotEvents(), [
                "predecode:sfx/chime.wav",
                "preclaim(forResume:false)",
                "reconcileClaim",
            ])
            XCTAssertTrue(backend.snapshotStartedIds().isEmpty)
            XCTAssertEqual(player.activeVoiceCount, 0)
        }
    }

    func testPostDecodeCancellationSkipsPreclaimAndStartVoiceAndRapidLoopReplacementsStayBounded() async throws {
        final class BlockingDecodeBackend: Scene3dAudioBackend, @unchecked Sendable {
            private let lock = NSLock()
            private var blockedOnce = false
            let decodeEntered = DispatchSemaphore(value: 0)
            let allowDecodeFinish = DispatchSemaphore(value: 0)
            private(set) var predecodeCount = 0
            private(set) var preclaimCount = 0
            private(set) var startedIds: [UInt64] = []

            func predecodeClip(path: String, bytes: Data) -> Bool {
                let shouldBlock: Bool = lock.withLock {
                    predecodeCount += 1
                    guard !blockedOnce else { return false }
                    blockedOnce = true
                    return true
                }
                if shouldBlock {
                    decodeEntered.signal()
                    _ = allowDecodeFinish.wait(timeout: .now() + 5.0)
                }
                return true
            }

            func prepareAudioSessionForPlayback(forResume: Bool) -> Bool {
                lock.withLock {
                    preclaimCount += 1
                    return true
                }
            }

            func startVoice(
                id: UInt64,
                path: String,
                bytes: Data,
                volume: Float,
                pitch: Float,
                looping: Bool,
                muted: Bool,
                paused: Bool,
                onEnded: @escaping @Sendable (UInt64) -> Void
            ) -> Bool {
                lock.withLock {
                    startedIds.append(id)
                    return true
                }
            }

            func stopVoice(id: UInt64) {}
            func setMuted(_ muted: Bool) {}
            func setPaused(_ paused: Bool) {}
            func invalidateClip(path: String) {}
            func dispose() {}

            func snapshot() -> (predecodes: Int, preclaims: Int, startedIds: [UInt64]) {
                lock.withLock { (predecodeCount, preclaimCount, startedIds) }
            }
        }

        let wav = Self.makePCM16MonoWAV(sampleCount: 128)

        // Part A: Stopping owner 0 while voice 1 is blocked inside `predecodeClip`
        // prevents both `.ambient` preclaim and `startVoice` from ever firing.
        do {
            let backend = BlockingDecodeBackend()
            let player = Scene3dAudioPlayer(backend: backend)
            defer { player.dispose() }
            player.registerClip(path: "sfx/chime.wav", bytes: wav)

            player.handleNonBlocking(Scene3dAudioCommand(
                action: .play,
                ownerId: Scene3dAudioPlayer.sessionAudioOwnerId,
                path: "sfx/chime.wav"
            ))
            XCTAssertEqual(backend.decodeEntered.wait(timeout: .now() + 2.0), .success)

            player.stopOwnerNonBlocking(Scene3dAudioPlayer.sessionAudioOwnerId)
            backend.allowDecodeFinish.signal()
            await player.waitForPendingProcessorSyncsForTesting()

            let snap = backend.snapshot()
            XCTAssertEqual(snap.predecodes, 1)
            XCTAssertEqual(snap.preclaims, 0, "Cancelled voice must never claim AVAudioSession after decode")
            XCTAssertTrue(snap.startedIds.isEmpty, "Cancelled voice must never start after decode")
            XCTAssertEqual(player.activeVoiceCount, 0)
        }

        // Part B: 200 rapid looping replacements while voice 1 is stalled in `predecodeClip`
        // coalesce directly out of `pendingVoiceOps`, keeping the queue O(1) bounded.
        do {
            let backend = BlockingDecodeBackend()
            let player = Scene3dAudioPlayer(backend: backend)
            defer { player.dispose() }
            player.registerClip(path: "sfx/loop.wav", bytes: wav)

            let loopCmd = Scene3dAudioCommand(
                action: .play,
                ownerId: Scene3dAudioPlayer.sessionAudioOwnerId,
                path: "sfx/loop.wav",
                looping: true
            )
            player.handleNonBlocking(loopCmd) // voice id = 1 (stalls in predecodeClip)
            XCTAssertEqual(backend.decodeEntered.wait(timeout: .now() + 2.0), .success)

            for _ in 0..<200 {
                player.handleNonBlocking(loopCmd) // voice ids 2...201
            }
            // Queue holds only `.stopVoice(1)` + `.startVoice(201)` (evicted unstarted ops dropped).
            XCTAssertLessThanOrEqual(
                player.pendingVoiceOpCountForTesting,
                2,
                "Cancelled unstarted startVoice ops must coalesce out of pendingVoiceOps"
            )

            backend.allowDecodeFinish.signal()
            await player.waitForPendingProcessorSyncsForTesting()

            let snap = backend.snapshot()
            XCTAssertEqual(snap.predecodes, 2, "Only stalled voice 1 and surviving voice 201 should decode")
            XCTAssertEqual(snap.startedIds, [201], "Only final surviving voice 201 must reach startVoice")
            XCTAssertEqual(player.activeVoiceCount, 1)
            XCTAssertEqual(player.pendingVoiceOpCountForTesting, 0)
        }
    }

    func testMultiReplyDeliveriesInSingleFrameShareSyncTurnByteBudget() async throws {
        final class CostTrackingByteSource: NuxMachineByteSource, @unchecked Sendable {
            private let lock = NSLock()
            let payloads: [String: Data]
            let failedVerificationCost: Int
            private(set) var syncLookups: [(path: String, maxBytes: Int)] = []

            init(payloads: [String: Data], failedVerificationCost: Int) {
                self.payloads = payloads
                self.failedVerificationCost = failedVerificationCost
            }

            func bytes(for path: String) async throws -> Data {
                guard let data = payloads[path] else {
                    throw NuxMachineByteSourceFault.noFile(path)
                }
                return data
            }

            func cachedBytesSyncWithCost(for path: String, maxBytes: Int) -> (data: Data?, bytesRead: Int) {
                lock.withLock {
                    syncLookups.append((path, maxBytes))
                }
                return (nil, min(maxBytes, failedVerificationCost))
            }

            func snapshotSyncLookups() -> [(path: String, maxBytes: Int)] {
                lock.withLock { syncLookups }
            }
        }

        let planBytes = try XCTUnwrap(Data(base64Encoded: Self.multiReplyAudioPlanBase64))
        let wav = Self.makePCM16MonoWAV(sampleCount: 128)
        let source = CostTrackingByteSource(
            payloads: [
                "sfx/a.wav": wav,
                "sfx/b.wav": wav,
                "sfx/c.wav": wav,
            ],
            failedVerificationCost: NuxMachineEdge.maxSyncAssetBytes
        )
        let backend = MockAudioBackend()
        let audioPlayer = Scene3dAudioPlayer(backend: backend)
        let session = try NuxMachineSession(standalonePlan: planBytes)
        let edge = NuxMachineEdge(
            session: session,
            store: RejectingStore(),
            bytes: source,
            callHandler: { _ in
                Task { .answer([.bool(true)]) }
            },
            scene3dAudio: audioPlayer,
            onReport: { _ in }
        )

        let now: Int64 = 90_000
        await edge.start(event: "opened", now: now)
        // Wait until all 3 awaited client calls (`fetch_a`, `fetch_b`, `fetch_c`) have landed in `mailbox`.
        await edge.storeAnswered()
        XCTAssertTrue(source.snapshotSyncLookups().isEmpty)

        // Single frame turn processes all 3 mailbox replies as 3 separate `deliver(...)` calls
        // sharing ONE 4 MiB `remainingSyncTurnBytes` budget across `inTurn(...)`.
        _ = await edge.frame(elapsedSeconds: 0, now: now + 16)
        let lookupsAfterFrame = source.snapshotSyncLookups()
        let totalMaxRequested = lookupsAfterFrame.reduce(0) { $0 + $1.maxBytes }
        XCTAssertEqual(
            lookupsAfterFrame.count,
            2,
            "3rd reply in same frame turn must skip sync cache after 2x2 MiB exhausts 4 MiB turn cap: \(lookupsAfterFrame)"
        )
        XCTAssertLessThanOrEqual(
            totalMaxRequested,
            NuxMachineEdge.maxSyncTurnBytes,
            "Multi-reply deliveries in one frame turn must share the 4 MiB sync turn cap: \(lookupsAfterFrame)"
        )

        // All 3 clips still arrive via async fallback and play cleanly with zero faults!
        await edge.assetsAnswered()
        _ = await edge.frame(elapsedSeconds: 0, now: now + 32)
        await audioPlayer.waitForPendingProcessorSyncsForTesting()

        let startedPaths = Set(backend.snapshotStarted().map(\.path))
        XCTAssertEqual(startedPaths, ["sfx/a.wav", "sfx/b.wav", "sfx/c.wav"])
        let fault = await edge.fault
        XCTAssertNil(fault)
        try await edge.close(reason: .cancelled)
        await audioPlayer.waitForPendingProcessorSyncsForTesting()
    }

    func testColdFinishingOneShotSurvivesCloseFinishedAndTimeoutOrDismissCancelsCleanly() async throws {
        let planBytes = try XCTUnwrap(Data(base64Encoded: Self.falMediaAudioPlanBase64))
        let mp3Bytes = Self.makeMP3SyncStub(frames: 2)

        // Part A: Cold `play_audio` + `exit` followed immediately by `close(reason: .finished)`
        // preserves the pending one-shot through an async load, plays it, and disposes cleanly
        // with zero leaks once it finishes.
        do {
            let gatedBytes = GatedByteSource(payloads: [Self.falMediaAudioPath: mp3Bytes])
            let backend = MockAudioBackend()
            weak var weakPlayer: Scene3dAudioPlayer?

            do {
                let audioPlayer = Scene3dAudioPlayer(oneShotDrainSafetyTimeout: 5.0, backend: backend)
                weakPlayer = audioPlayer
                let session = try NuxMachineSession(plan: planBytes)
                let edge = NuxMachineEdge(
                    session: session,
                    store: RejectingStore(),
                    bytes: gatedBytes,
                    scene3dAudio: audioPlayer,
                    onReport: { _ in }
                )

                await edge.start(event: "opened", now: 95_000)
                // Trigger `finish` (queues cold one-shot + `exit`) while bytes are still gated,
                // then immediately close with `.finished` before bytes arrive.
                try await edge.setResourceJSON(name: "cmd", json: "\"finish\"", now: 95_050)
                try await edge.close(reason: .finished)

                XCTAssertFalse(backend.isDisposed)
                XCTAssertTrue(audioPlayer.isRetainingForOneShotDrain)
                XCTAssertTrue(backend.snapshotStarted().isEmpty)
            }

            // Player stays self-retained after edge + local references drop while awaiting cold load.
            XCTAssertNotNil(weakPlayer)
            gatedBytes.releaseAll()

            let playDeadline = Date().addingTimeInterval(2.0)
            while backend.snapshotStarted().isEmpty && Date() < playDeadline {
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            let started = backend.snapshotStarted()
            XCTAssertFalse(started.isEmpty, "Cold finishing one-shot must load and play after close(.finished)")
            XCTAssertTrue(started.allSatisfy { $0.path == Self.falMediaAudioPath && !$0.looping })
            XCTAssertFalse(backend.isDisposed)

            for voice in started {
                backend.simulateEnded(id: voice.id)
            }
            let disposeDeadline = Date().addingTimeInterval(2.0)
            while (!backend.isDisposed || weakPlayer != nil) && Date() < disposeDeadline {
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            XCTAssertTrue(backend.isDisposed)
            XCTAssertNil(weakPlayer)
        }

        // Part B: If a cold finishing load stalls, `oneShotDrainSafetyTimeout` cancels the load,
        // disposes the backend, and releases self-retention without leaking.
        do {
            let gatedBytes = GatedByteSource(payloads: [Self.falMediaAudioPath: mp3Bytes])
            let backend = MockAudioBackend()
            weak var weakPlayer: Scene3dAudioPlayer?

            do {
                let audioPlayer = Scene3dAudioPlayer(oneShotDrainSafetyTimeout: 0.06, backend: backend)
                weakPlayer = audioPlayer
                let session = try NuxMachineSession(plan: planBytes)
                let edge = NuxMachineEdge(
                    session: session,
                    store: RejectingStore(),
                    bytes: gatedBytes,
                    scene3dAudio: audioPlayer,
                    onReport: { _ in }
                )

                await edge.start(event: "opened", now: 96_000)
                try await edge.setResourceJSON(name: "cmd", json: "\"finish\"", now: 96_050)
                try await edge.close(reason: .finished)
                XCTAssertTrue(audioPlayer.isRetainingForOneShotDrain)
            }

            let timeoutDeadline = Date().addingTimeInterval(2.0)
            while (!backend.isDisposed || weakPlayer != nil) && Date() < timeoutDeadline {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertTrue(backend.isDisposed)
            XCTAssertNil(weakPlayer)
            XCTAssertTrue(backend.snapshotStarted().isEmpty)
            // Release gate after disposal to ensure late continuation causes no crash or playback.
            gatedBytes.releaseAll()
            try await Task.sleep(nanoseconds: 30_000_000)
            XCTAssertTrue(backend.snapshotStarted().isEmpty)
        }

        // Part C: Explicit `close(reason: .dismissed)` cancels cold pending one-shots immediately.
        do {
            let gatedBytes = GatedByteSource(payloads: [Self.falMediaAudioPath: mp3Bytes])
            let backend = MockAudioBackend()
            let audioPlayer = Scene3dAudioPlayer(backend: backend)
            let session = try NuxMachineSession(plan: planBytes)
            let edge = NuxMachineEdge(
                session: session,
                store: RejectingStore(),
                bytes: gatedBytes,
                scene3dAudio: audioPlayer,
                onReport: { _ in }
            )

            await edge.start(event: "opened", now: 97_000)
            try await edge.setResourceJSON(name: "cmd", json: "\"finish\"", now: 97_050)
            try await edge.close(reason: .dismissed)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertTrue(backend.isDisposed)

            gatedBytes.releaseAll()
            try await Task.sleep(nanoseconds: 30_000_000)
            XCTAssertTrue(backend.snapshotStarted().isEmpty)
        }
    }

    func testQueuedClipReplacementPreservesInvalidationAcrossInterveningStartVoice() async throws {
        /// Mimics `AVAudioEngineScene3dBackend`'s path-keyed decoded PCM cache so a dropped
        /// `.invalidateClip` causes voice 2 to read stale bytes A instead of replacement bytes B.
        final class PathCachedDecodeBackend: Scene3dAudioBackend, @unchecked Sendable {
            private let lock = NSLock()
            let blockerEntered = DispatchSemaphore(value: 0)
            let allowBlockerFinish = DispatchSemaphore(value: 0)
            private var decodedCache: [String: Data] = [:]
            private(set) var playedPayloads: [(path: String, bytes: Data)] = []

            func predecodeClip(path: String, bytes: Data) -> Bool {
                if path == "sfx/blocker.wav" {
                    blockerEntered.signal()
                    _ = allowBlockerFinish.wait(timeout: .now() + 5.0)
                }
                lock.withLock {
                    if decodedCache[path] == nil {
                        decodedCache[path] = bytes
                    }
                }
                return true
            }

            func startVoice(
                id: UInt64,
                path: String,
                bytes: Data,
                volume: Float,
                pitch: Float,
                looping: Bool,
                muted: Bool,
                paused: Bool,
                onEnded: @escaping @Sendable (UInt64) -> Void
            ) -> Bool {
                lock.withLock {
                    let cached = decodedCache[path] ?? bytes
                    decodedCache[path] = cached
                    playedPayloads.append((path: path, bytes: cached))
                    return true
                }
            }

            func invalidateClip(path: String) {
                lock.withLock {
                    decodedCache.removeValue(forKey: path)
                }
            }

            func stopVoice(id: UInt64) {}
            func setMuted(_ muted: Bool) {}
            func setPaused(_ paused: Bool) {}
            func dispose() {}

            func snapshotPlayedPayloads() -> [(path: String, bytes: Data)] {
                lock.withLock { playedPayloads }
            }
        }

        let backend = PathCachedDecodeBackend()
        let player = Scene3dAudioPlayer(backend: backend)
        defer { player.dispose() }

        let blockerBytes = Data([0x01, 0x02, 0x03, 0x04])
        let bytesA = Data([0xAA, 0xAA, 0xAA, 0xAA])
        let bytesB = Data([0xBB, 0xBB, 0xBB, 0xBB])

        player.registerClip(path: "sfx/blocker.wav", bytes: blockerBytes)
        player.handleNonBlocking(Scene3dAudioCommand(
            action: .play, ownerId: 0, path: "sfx/blocker.wav"
        ))
        XCTAssertEqual(backend.blockerEntered.wait(timeout: .now() + 2.0), .success)

        // While reconciler is busy: register A -> play -> register B -> play.
        // The second invalidation MUST NOT coalesce with the first across the intervening start.
        player.registerClip(path: "sfx/swap.wav", bytes: bytesA)
        player.handleNonBlocking(Scene3dAudioCommand(
            action: .play, ownerId: 0, path: "sfx/swap.wav"
        ))
        player.registerClip(path: "sfx/swap.wav", bytes: bytesB)
        player.handleNonBlocking(Scene3dAudioCommand(
            action: .play, ownerId: 0, path: "sfx/swap.wav"
        ))

        backend.allowBlockerFinish.signal()
        await player.waitForPendingProcessorSyncsForTesting()

        let swapPlays = backend.snapshotPlayedPayloads()
            .filter { $0.path == "sfx/swap.wav" }
            .map(\.bytes)
        XCTAssertEqual(swapPlays, [bytesA, bytesB], "Replacement clip B must invalidate cached PCM from intervening play A")
    }

    func testScene3dStopIgnoresLoopingFlagAndTerminatesOneShots() async throws {
        let wav = Self.makePCM16MonoWAV(sampleCount: 128)

        // Sync `handle(_:)` path (used by `<scene3d>` host commands).
        do {
            let backend = MockAudioBackend()
            let player = Scene3dAudioPlayer(backend: backend)
            defer { player.dispose() }
            player.registerClip(path: "sfx/chime.wav", bytes: wav)

            player.handle(Scene3dAudioCommand(action: .play, ownerId: 1, path: "sfx/chime.wav", looping: false))
            player.handle(Scene3dAudioCommand(action: .play, ownerId: 1, path: "sfx/chime.wav", looping: true))
            XCTAssertEqual(player.activeVoiceCount, 2)

            // Stop payload with `looping: true` MUST still terminate BOTH one-shot and looping voices!
            let parsedStop = try XCTUnwrap(Scene3dAudioCommand.parse(NuxieNativeHostCommand(
                name: "scene3d.audio",
                value: .object([
                    NuxieNativeHostField(key: "action", value: .string("stop")),
                    NuxieNativeHostField(key: "path", value: .string("sfx/chime.wav")),
                    NuxieNativeHostField(key: "ownerId", value: .number(1)),
                    NuxieNativeHostField(key: "looping", value: .bool(true)),
                ])
            )))
            XCTAssertTrue(parsedStop.looping)
            player.handle(parsedStop)
            XCTAssertEqual(player.activeVoiceCount, 0)
            XCTAssertEqual(Set(backend.snapshotStoppedIds()), [1, 2])
        }

        // Non-blocking `handleNonBlocking(_:)` path.
        do {
            let backend = MockAudioBackend()
            let player = Scene3dAudioPlayer(backend: backend)
            defer { player.dispose() }
            player.registerClip(path: "sfx/chime.wav", bytes: wav)

            player.handleNonBlocking(Scene3dAudioCommand(action: .play, ownerId: 1, path: "sfx/chime.wav", looping: false))
            player.handleNonBlocking(Scene3dAudioCommand(action: .play, ownerId: 1, path: "sfx/chime.wav", looping: true))
            await player.waitForPendingProcessorSyncsForTesting()
            XCTAssertEqual(player.activeVoiceCount, 2)

            player.handleNonBlocking(Scene3dAudioCommand(action: .stop, ownerId: 1, path: "sfx/chime.wav", looping: true))
            await player.waitForPendingProcessorSyncsForTesting()
            XCTAssertEqual(player.activeVoiceCount, 0)
            XCTAssertEqual(Set(backend.snapshotStoppedIds()), [1, 2])
        }
    }

    // MARK: - 4. Standalone NuxSession End-to-End & Trust Policy Parity

    @MainActor
    func testStandaloneNuxSessionRoutesNuxAudioAndEnforcesUnsignedRemoteUnsafeTrustPolicy() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("nux-audio-session-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let planBytes = try XCTUnwrap(Data(base64Encoded: Self.standaloneAudioPlanBase64))
        let wav = Self.makePCM16MonoWAV(sampleCount: 512)
        let mp3 = Self.makeMP3SyncStub()
        let bundleDir = try Self.writeStandaloneBundleDirectory(
            to: tempRoot.appendingPathComponent("audio-bundle", isDirectory: true),
            planBytes: planBytes,
            assets: [
                (path: "sfx/bed.mp3", contentType: "audio/mpeg", bytes: mp3),
                (path: "sfx/chime.wav", contentType: "audio/wav", bytes: wav),
                (path: "sfx/ambience.wav", contentType: "audio/wav", bytes: wav),
            ]
        )

        // 1. Trusted `.development` bundle plays `nux/audio`, never leaks to custom `sendHandlers`,
        //    preserves finishing one-shots on `exit`, and cancels everything on explicit `dismiss()`.
        do {
            let loaded = try await NuxLoader().load(.localDirectory(url: bundleDir, trust: .development))
            let backend = MockAudioBackend()
            let audioPlayer = Scene3dAudioPlayer(oneShotDrainSafetyTimeout: 5.0, backend: backend)
            let leakedAudioCount = CallRecorder()
            let customPingCount = CallRecorder()

            let config = NuxConfiguration(
                sendHandlers: [
                    NuxExternKey(library: "nux/audio", name: "play_audio"): { _ in
                        leakedAudioCount.record(library: "nux/audio", name: "play_audio")
                        return .ok()
                    },
                    NuxExternKey(library: "nux/audio", name: "stop_audio"): { _ in
                        leakedAudioCount.record(library: "nux/audio", name: "stop_audio")
                        return .ok()
                    },
                    NuxExternKey(library: nil, name: "custom_ping"): { _ in
                        customPingCount.record(library: nil, name: "custom_ping")
                        return .ok()
                    },
                ]
            )
            let session = try NuxSession(bundle: loaded, configuration: config)
            session.scene3dAudioOverride = audioPlayer
            try await session.startForTesting(now: 60_000)

            // Wait for background verified asset fetches & automatic mailbox drain to open the screen
            // (registering `sfx/chime.wav`) and start `sfx/bed.mp3`.
            let openDeadline = Date().addingTimeInterval(2.0)
            while (backend.snapshotStarted().isEmpty || !audioPlayer.hasClip(path: "sfx/chime.wav")) && Date() < openDeadline {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertTrue(audioPlayer.hasClip(path: "sfx/chime.wav"))
            XCTAssertEqual(backend.snapshotStarted().first?.path, "sfx/bed.mp3")
            XCTAssertEqual(backend.snapshotStarted().first?.looping, true)

            try await session.setResource("cmd", value: .string("ping"), now: 60_100)
            let pingDeadline = Date().addingTimeInterval(1.0)
            while customPingCount.snapshot().isEmpty && Date() < pingDeadline {
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            XCTAssertEqual(customPingCount.snapshot().count, 1)
            XCTAssertTrue(leakedAudioCount.snapshot().isEmpty, "nux/audio sends must never leak to NuxExternRouter custom handlers")

            // Normal `exit` stops looping bed while preserving finishing one-shot until natural completion.
            try await session.setResource("cmd", value: .string("finish"), now: 60_200)
            let finishDeadline = Date().addingTimeInterval(2.0)
            while session.outcome == nil && Date() < finishDeadline {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertEqual(session.outcome, .exited)
            XCTAssertEqual(backend.snapshotStoppedIds(), [1])
            XCTAssertEqual(backend.snapshotStarted().count, 2)
            XCTAssertFalse(backend.isDisposed)
            XCTAssertEqual(audioPlayer.activeVoiceCount, 1)

            backend.simulateEnded(id: 2)
            let disposeDeadline = Date().addingTimeInterval(1.0)
            while !backend.isDisposed && Date() < disposeDeadline {
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            XCTAssertTrue(backend.isDisposed)
            await session.close()
        }

        // 2. Explicit `session.dismiss()` immediately stops ALL session audio (loops & one-shots).
        do {
            let loaded = try await NuxLoader().load(.localDirectory(url: bundleDir, trust: .development))
            let backend = MockAudioBackend()
            let audioPlayer = Scene3dAudioPlayer(backend: backend)
            let session = try NuxSession(bundle: loaded, configuration: NuxConfiguration())
            session.scene3dAudioOverride = audioPlayer
            try await session.startForTesting(now: 70_000)

            let openDeadline = Date().addingTimeInterval(2.0)
            while (backend.snapshotStarted().isEmpty || !audioPlayer.hasClip(path: "sfx/chime.wav")) && Date() < openDeadline {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertTrue(audioPlayer.hasClip(path: "sfx/chime.wav"))
            try await session.setResource("cmd", value: .string("chime"), now: 70_100)
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertEqual(audioPlayer.activeVoiceCount, 2)

            await session.dismiss(reason: "cancelled_by_user")
            await audioPlayer.waitForPendingProcessorSyncsForTesting()
            XCTAssertEqual(session.outcome, .dismissed(reason: "cancelled_by_user"))
            XCTAssertTrue(backend.isDisposed)
            XCTAssertEqual(audioPlayer.activeVoiceCount, 0)
        }

        // 3. `.unsignedRemoteUnsafe(allowHostExterns: false)` gates audio playback cleanly
        //    without leaking to custom handlers or faulting the session.
        do {
            let loaded = try await NuxLoader().load(.localDirectory(
                url: bundleDir,
                trust: .unsignedRemoteUnsafe(allowHostExterns: false)
            ))
            let backend = MockAudioBackend()
            let audioPlayer = Scene3dAudioPlayer(backend: backend)
            let leakedCount = CallRecorder()
            let config = NuxConfiguration(
                sendHandlers: [
                    NuxExternKey(library: "nux/audio", name: "play_audio"): { _ in
                        leakedCount.record(library: "nux/audio", name: "play_audio")
                        return .ok()
                    },
                ]
            )
            let session = try NuxSession(bundle: loaded, configuration: config)
            session.scene3dAudioOverride = audioPlayer
            try await session.startForTesting(now: 80_000)
            try await session.setResource("cmd", value: .string("chime"), now: 80_100)
            try await Task.sleep(nanoseconds: 120_000_000)

            XCTAssertTrue(backend.snapshotStarted().isEmpty, "unsignedRemoteUnsafe(allowHostExterns: false) must block audio playback")
            XCTAssertTrue(leakedCount.snapshot().isEmpty, "nux/audio must not leak even when blocked by trust policy")
            XCTAssertTrue(session.isOpen, "Gating audio under unsignedRemoteUnsafe must not fault the session")
            await session.close()
        }
    }

    private static func writeStandaloneBundleDirectory(
        to directory: URL,
        planBytes: Data,
        assets: [(path: String, contentType: String, bytes: Data)]
    ) throws -> URL {
        let fm = FileManager.default
        let shaDir = directory.appendingPathComponent("sha256", isDirectory: true)
        try fm.createDirectory(at: shaDir, withIntermediateDirectories: true)
        try planBytes.write(to: directory.appendingPathComponent("plan.bin"))

        var assetEntries: [[String: Any]] = []
        for asset in assets {
            let digest = sha256Hex(asset.bytes)
            let key = "sha256/\(digest)"
            try asset.bytes.write(to: shaDir.appendingPathComponent(digest))
            assetEntries.append([
                "path": asset.path,
                "kind": "audio",
                "key": key,
                "sha256": digest,
                "sizeBytes": asset.bytes.count,
                "contentType": asset.contentType,
            ])
        }

        let manifestObj: [String: Any] = [
            "schema": "nux.bundle.v2",
            "mode": "standalone",
            "bundleId": "com.acme.audio.dispatch",
            "version": 1,
            "createdAt": "2026-12-26T19:00:00Z",
            "minRuntime": [
                "planFormat": 44,
                "engineApi": 4,
            ],
            "program": [
                "key": "plan.bin",
                "sha256": sha256Hex(planBytes),
                "sizeBytes": planBytes.count,
                "contentType": "application/octet-stream",
            ],
            "assets": assetEntries,
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifestObj, options: [.sortedKeys])
        try manifestData.write(to: directory.appendingPathComponent("manifest.json"))
        return directory
    }
}
#endif
