import CryptoKit
import Foundation

/// Fail-closed ingestor for inline gzipped blobs returned by `POST /v1/sync`
/// (`response.blobs`).
///
/// Every inline blob must:
/// 1. Have a valid lowercase 64-hex SHA-256 key referenced as `plan.sha256` or an
///    asset `sha256` in an Ed25519-verified `PrimerPublication` (with unambiguous
///    `sizeBytes` across all verified publications).
/// 2. Use `"gzip"` encoding with `raw_size_bytes == expectedSizeBytes` within the
///    hard cap (`maxBlobRawBytes`).
/// 3. Pass strict Base64 decoding within the compressed size cap.
/// 4. Decompress via strict bounded RFC 1952 gunzip enforcing exact `raw_size_bytes`
///    and rejecting gzip bombs, CRC mismatches, and trailing bytes.
/// 5. Match `SHA256(decoded) == key` before atomic write into `PrimerFiles`.
package enum PrimerBootstrapBlobIngestor {
    package static let maxBlobRawBytes = 4 * 1_024 * 1_024
    package static let maxBlobCompressedBytes = 1_048_576
    package static let maxBlobBase64Bytes = 1_500_000

    /// Ingests verified inline blobs into `files`. Returns the number of blobs
    /// newly written or already valid on disk.
    @discardableResult
    package static func ingest(
        blobs: [String: SyncInlineBlob],
        verifiedPublications: [PrimerPublication],
        files: PrimerFiles
    ) async -> Int {
        guard !blobs.isEmpty, !verifiedPublications.isEmpty else { return 0 }

        var expectedSizes: [String: Int] = [:]
        var conflictedHashes: Set<String> = []

        func register(sha256: String, sizeBytes: Int) {
            guard PrimerPublicationValidation.isValidSHA256(sha256), sizeBytes >= 0 else { return }
            if let existing = expectedSizes[sha256], existing != sizeBytes {
                conflictedHashes.insert(sha256)
                expectedSizes.removeValue(forKey: sha256)
            } else if !conflictedHashes.contains(sha256) {
                expectedSizes[sha256] = sizeBytes
            }
        }

        for publication in verifiedPublications where publication.hasVerifiedEd25519Signature {
            register(sha256: publication.plan.sha256, sizeBytes: publication.plan.sizeBytes)
            for asset in publication.assets {
                register(sha256: asset.sha256, sizeBytes: asset.sizeBytes)
            }
        }

        guard !expectedSizes.isEmpty else { return 0 }

        var ingestedCount = 0
        for key in blobs.keys.sorted() {
            guard !Task.isCancelled else { break }
            guard let blob = blobs[key] else { continue }

            guard PrimerPublicationValidation.isValidSHA256(key),
                  !conflictedHashes.contains(key),
                  let expectedSize = expectedSizes[key] else {
                LogWarning("PrimerBootstrapBlobIngestor rejected unreferenced or conflicted inline blob \(key, privacy: .publicValue)")
                continue
            }

            guard blob.encoding == "gzip" else {
                LogWarning("PrimerBootstrapBlobIngestor rejected unsupported encoding '\(blob.encoding, privacy: .publicValue)' for \(key, privacy: .publicValue)")
                continue
            }

            guard blob.rawSizeBytes == expectedSize,
                  blob.rawSizeBytes >= 0,
                  blob.rawSizeBytes <= maxBlobRawBytes else {
                LogWarning("PrimerBootstrapBlobIngestor rejected size mismatch for \(key, privacy: .publicValue): declared=\(blob.rawSizeBytes) expected=\(expectedSize)")
                continue
            }

            if await files.protectVerifiedStoredFile(sha256: key, expectedSize: expectedSize) {
                continue
            }

            guard blob.dataBase64.utf8.count <= maxBlobBase64Bytes,
                  let compressed = PrimerBundleSignatureVerifier.decodeBase64Strict(blob.dataBase64),
                  compressed.count <= maxBlobCompressedBytes else {
                LogWarning("PrimerBootstrapBlobIngestor rejected invalid or oversized base64 for \(key, privacy: .publicValue)")
                continue
            }

            let decoded: Data
            do {
                decoded = try compressed.gunzippedBounded(
                    exactExpectedSize: expectedSize,
                    maxBytes: maxBlobRawBytes
                )
            } catch {
                LogWarning("PrimerBootstrapBlobIngestor rejected gzip payload for \(key, privacy: .publicValue): \(error)")
                continue
            }

            guard decoded.count == blob.rawSizeBytes, decoded.count == expectedSize else {
                LogWarning("PrimerBootstrapBlobIngestor rejected post-gunzip length mismatch for \(key, privacy: .publicValue)")
                continue
            }

            let actualSha256 = SHA256.hash(data: decoded).map { String(format: "%02x", $0) }.joined()
            guard actualSha256 == key else {
                LogWarning("PrimerBootstrapBlobIngestor rejected SHA-256 mismatch for \(key, privacy: .publicValue)")
                continue
            }

            do {
                _ = try await files.ingestVerifiedBlob(
                    sha256: key,
                    bytes: decoded,
                    expectedSize: expectedSize
                )
                ingestedCount += 1
            } catch is CancellationError {
                break
            } catch {
                LogWarning("PrimerBootstrapBlobIngestor failed to persist \(key, privacy: .publicValue): \(error)")
            }
        }

        return ingestedCount
    }
}
